import copy
import hashlib
import json
import os
import sqlite3
import sys
import tempfile
import unittest
from pathlib import Path

sys.path.insert(0, str(Path(__file__).resolve().parents[1] / "scripts"))
import xui_egress as installer


def varint(value):
    output = bytearray()
    while value > 0x7F:
        output.append((value & 0x7F) | 0x80)
        value >>= 7
    output.append(value)
    return bytes(output)


def bytes_field(number, value):
    return varint(number << 3 | 2) + varint(len(value)) + value


def geodata_entry(code, child_count=1):
    return bytes_field(1, code.encode()) + b"".join(
        bytes_field(2, b"\x0a\x01x") for _ in range(child_count)
    )


def geodata_list(*entries):
    return b"".join(bytes_field(1, entry) for entry in entries)


def template_fixture():
    return {
        "outbounds": [
            {
                "protocol": "freedom",
                "settings": {"finalRules": [{"action": "block", "ip": ["geoip:private"]}]},
                "tag": "direct",
            },
            {"protocol": "blackhole", "settings": {}, "tag": "blocked"},
            {"protocol": "freedom", "settings": {}, "tag": "custom-egress"},
        ],
        "routing": {
            "domainStrategy": "AsIs",
            "rules": [
                {"inboundTag": ["api"], "outboundTag": "api", "type": "field"},
                {"ip": ["geoip:private"], "outboundTag": "blocked", "type": "field"},
                {"outboundTag": "blocked", "protocol": ["bittorrent"], "type": "field"},
                {"domain": ["domain:example.org"], "outboundTag": "direct", "type": "field"},
            ],
        },
    }


class ChecksumAndGeodataTests(unittest.TestCase):
    def test_extracts_only_required_geosite_and_telegram_geoip_categories(self):
        source_site = geodata_list(
            geodata_entry("ir", 2),
            geodata_entry("CATEGORY-ADS-ALL", 3),
            geodata_entry("social", 2),
            geodata_entry("telegram", 4),
            geodata_entry("malware", 5),
        )
        source_ip = geodata_list(geodata_entry("us", 2), geodata_entry("telegram", 4))

        site, site_counts = installer.extract_categories(
            source_site, installer.GEOSITE_CATEGORIES, "geosite"
        )
        ip, ip_counts = installer.extract_categories(source_ip, installer.GEOIP_CATEGORIES, "geoip")

        self.assertEqual(list(site_counts), ["CATEGORY-ADS-ALL", "social", "telegram"])
        self.assertEqual(site_counts, {"CATEGORY-ADS-ALL": 3, "social": 2, "telegram": 4})
        self.assertEqual(ip_counts, {"telegram": 4})
        self.assertEqual(
            [installer._entry_code(value) for _, _, value in installer._fields(site)],
            ["CATEGORY-ADS-ALL", "social", "telegram"],
        )
        self.assertEqual(
            [installer._entry_code(value) for _, _, value in installer._fields(ip)], ["telegram"]
        )

    def test_missing_category_fails_closed(self):
        with self.assertRaisesRegex(installer.InstallerError, "missing required"):
            installer.extract_categories(
                geodata_list(geodata_entry("social")),
                installer.GEOSITE_CATEGORIES,
                "geosite",
            )

    def test_checksum_requires_expected_file_and_matching_sha256(self):
        payload = b"trusted test geodata"
        digest = hashlib.sha256(payload).hexdigest()
        self.assertEqual(
            installer.verify_checksum(payload, f"{digest}  release/geosite.dat\n".encode(), "geosite.dat"),
            digest,
        )
        with self.assertRaisesRegex(installer.InstallerError, "verification failed"):
            installer.verify_checksum(payload, f"{'0' * 64}  geosite.dat\n".encode(), "geosite.dat")
        with self.assertRaisesRegex(installer.InstallerError, "different file"):
            installer.verify_checksum(payload, f"{digest}  geoip.dat\n".encode(), "geosite.dat")
        with self.assertRaisesRegex(installer.InstallerError, "exactly one"):
            installer.verify_checksum(payload, b"", "geosite.dat")


class InputAndNoClobberTests(unittest.TestCase):
    def test_validates_host_port_and_secret_lengths(self):
        valid = installer.validate_credentials(
            {"host": "socks.example.net", "port": "1080", "username": "name", "password": "secret"}
        )
        self.assertEqual(valid["port"], 1080)
        for invalid in (
            {"host": "not a host", "port": 1080, "username": "u", "password": "p"},
            {"host": "proxy.example", "port": 0, "username": "u", "password": "p"},
            {"host": "proxy.example", "port": 65536, "username": "u", "password": "p"},
            {"host": "proxy.example", "port": 1080, "username": "", "password": "p"},
            {"host": "proxy.example", "port": 1080, "username": "u", "password": ""},
        ):
            with self.subTest(invalid=invalid), self.assertRaises(installer.InstallerError):
                installer.validate_credentials(invalid)

    def test_credentials_file_is_private_and_invalid_input_creates_no_file(self):
        with tempfile.TemporaryDirectory() as temp_dir:
            path = Path(temp_dir) / "credentials.json"
            installer.write_credentials(path, "socks.example.net", "1080", "name", "secret")
            self.assertEqual(installer._read_credentials(path)["password"], "secret")
            if os.name == "posix":
                self.assertEqual(path.stat().st_mode & 0o777, 0o600)

            rejected = Path(temp_dir) / "invalid.json"
            with self.assertRaises(installer.InstallerError):
                installer.write_credentials(rejected, "bad host", "1080", "name", "secret")
            self.assertFalse(rejected.exists())

    def test_preflight_refuses_existing_install_without_touching_it(self):
        with tempfile.TemporaryDirectory() as temp_dir:
            existing = Path(temp_dir) / "x-ui"
            existing.mkdir()
            sentinel = existing / "keep.txt"
            sentinel.write_text("existing data", encoding="utf-8")

            with self.assertRaisesRegex(installer.InstallerError, "refusing to overwrite"):
                installer.preflight("ubuntu", 0, [existing], False)

            self.assertEqual(sentinel.read_text(encoding="utf-8"), "existing data")

    def test_preflight_rejects_non_root_and_unsupported_os(self):
        with self.assertRaisesRegex(installer.InstallerError, "as root"):
            installer.preflight("ubuntu", 1000, [], False)
        with self.assertRaisesRegex(installer.InstallerError, "Only Ubuntu"):
            installer.preflight("debian", 0, [], False)


class TemplateAndDatabaseTests(unittest.TestCase):
    def test_policy_order_preserves_private_ip_bittorrent_and_default_direct(self):
        original = template_fixture()
        protected = copy.deepcopy(original["routing"]["rules"][:3])
        result = installer.prepare_template(
            original,
            {"host": "socks.example.net", "port": 1080, "username": "u", "password": "secret"},
        )
        routes = result["routing"]["rules"]
        policy_domains = {
            "ext:ads_geosite.dat:social",
            "ext:ads_geosite.dat:telegram",
            "ext:ads_geosite.dat:CATEGORY-ADS-ALL",
        }
        policy = [
            rule
            for rule in routes
            if any(value in policy_domains for value in rule.get("domain", []))
            or rule.get("ip") == ["ext:telegram_geoip.dat:telegram"]
        ]

        self.assertEqual(routes[:3], protected)
        self.assertEqual(result["outbounds"][0]["tag"], "direct")
        self.assertEqual([rule["outboundTag"] for rule in policy], [
            "blocked", "blocked", "blocked", "ads-proxy"
        ])
        self.assertEqual(
            result["outbounds"][1]["settings"],
            {"address": "socks.example.net", "port": 1080, "user": "u", "pass": "secret"},
        )
        self.assertIn(original["outbounds"][2], result["outbounds"])
        self.assertEqual(
            result["routing"]["rules"][-1],
            {"domain": ["domain:example.org"], "outboundTag": "direct", "type": "field"},
        )

    def test_refuses_template_missing_protective_rules(self):
        broken = template_fixture()
        broken["routing"]["rules"] = [broken["routing"]["rules"][0]]
        with self.assertRaisesRegex(installer.InstallerError, "private-IP"):
            installer.prepare_template(
                broken,
                {"host": "socks.example.net", "port": 1080, "username": "u", "password": "p"},
            )

    def test_apply_updates_template_and_all_inbound_sniffing_transactionally(self):
        with tempfile.TemporaryDirectory() as temp_dir:
            db = Path(temp_dir) / "x-ui.db"
            candidate = Path(temp_dir) / "candidate.json"
            connection = sqlite3.connect(db)
            connection.executescript(
                """
                CREATE TABLE settings (key TEXT PRIMARY KEY, value TEXT NOT NULL);
                CREATE TABLE inbounds (id INTEGER PRIMARY KEY, sniffing TEXT);
                """
            )
            connection.execute(
                "INSERT INTO settings VALUES (?, ?)",
                ("xrayTemplateConfig", json.dumps(template_fixture())),
            )
            connection.executemany(
                "INSERT INTO inbounds (sniffing) VALUES (?)",
                [("",), ('{"enabled":false,"domainsExcluded":["example.org"]}',)],
            )
            connection.commit()
            connection.close()
            candidate.write_text(json.dumps(template_fixture()), encoding="utf-8")

            self.assertEqual(installer.apply_template(db, candidate), 2)

            connection = sqlite3.connect(db)
            sniffing = [json.loads(row[0]) for row in connection.execute("SELECT sniffing FROM inbounds")]
            self.assertTrue(all(item["enabled"] and item["routeOnly"] for item in sniffing))
            self.assertTrue(all(item["destOverride"] == ["http", "tls", "quic"] for item in sniffing))
            self.assertEqual(sniffing[1]["domainsExcluded"], ["example.org"])
            connection.close()

    def test_invalid_inbound_json_rolls_back_template_update(self):
        with tempfile.TemporaryDirectory() as temp_dir:
            db = Path(temp_dir) / "x-ui.db"
            candidate = Path(temp_dir) / "candidate.json"
            original = json.dumps(template_fixture())
            connection = sqlite3.connect(db)
            connection.executescript(
                """
                CREATE TABLE settings (key TEXT PRIMARY KEY, value TEXT NOT NULL);
                CREATE TABLE inbounds (id INTEGER PRIMARY KEY, sniffing TEXT);
                """
            )
            connection.execute("INSERT INTO settings VALUES (?, ?)", ("xrayTemplateConfig", original))
            connection.execute("INSERT INTO inbounds (sniffing) VALUES ('not-json')")
            connection.commit()
            connection.close()
            candidate.write_text(json.dumps({"new": "template"}), encoding="utf-8")

            with self.assertRaisesRegex(installer.InstallerError, "invalid sniffing JSON"):
                installer.apply_template(db, candidate)

            connection = sqlite3.connect(db)
            stored = connection.execute(
                "SELECT value FROM settings WHERE key='xrayTemplateConfig'"
            ).fetchone()[0]
            connection.close()
            self.assertEqual(stored, original)


if __name__ == "__main__":
    unittest.main()
