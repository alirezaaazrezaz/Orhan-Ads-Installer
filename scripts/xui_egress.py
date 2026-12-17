#!/usr/bin/env python3
"""Safe config and geodata helpers for the Sanaei egress installer."""

from __future__ import annotations

import argparse
import getpass
import hashlib
import hmac
import ipaddress
import json
import os
import re
import secrets
import sqlite3
import stat
import sys
import tempfile
import urllib.request
from datetime import datetime, timezone
from pathlib import Path, PurePosixPath
from typing import Iterator


GEOSITE_CATEGORIES = ("CATEGORY-ADS-ALL", "social", "telegram")
GEOIP_CATEGORIES = ("telegram",)
GEOSITE_URL = "https://raw.githubusercontent.com/Chocolate4U/Iran-v2ray-rules/release/geosite.dat"
GEOIP_URL = "https://raw.githubusercontent.com/Chocolate4U/Iran-v2ray-rules/release/geoip.dat"


class InstallerError(Exception):
    """An expected, actionable installation error."""


def _read_varint(data: bytes, offset: int) -> tuple[int, int]:
    value = 0
    for index in range(10):
        if offset >= len(data):
            raise InstallerError("Malformed geodata: truncated protobuf varint.")
        byte = data[offset]
        offset += 1
        if index == 9 and byte > 1:
            raise InstallerError("Malformed geodata: protobuf varint overflow.")
        value |= (byte & 0x7F) << (7 * index)
        if byte < 0x80:
            return value, offset
    raise InstallerError("Malformed geodata: protobuf varint overflow.")


def _fields(data: bytes) -> Iterator[tuple[int, int, bytes | int]]:
    offset = 0
    while offset < len(data):
        tag, offset = _read_varint(data, offset)
        number, wire_type = tag >> 3, tag & 7
        if number == 0:
            raise InstallerError("Malformed geodata: protobuf field number 0.")
        if wire_type == 0:
            value, offset = _read_varint(data, offset)
        elif wire_type == 1:
            end = offset + 8
            if end > len(data):
                raise InstallerError("Malformed geodata: truncated fixed64 field.")
            value, offset = data[offset:end], end
        elif wire_type == 2:
            length, offset = _read_varint(data, offset)
            end = offset + length
            if end > len(data):
                raise InstallerError("Malformed geodata: truncated bytes field.")
            value, offset = data[offset:end], end
        elif wire_type == 5:
            end = offset + 4
            if end > len(data):
                raise InstallerError("Malformed geodata: truncated fixed32 field.")
            value, offset = data[offset:end], end
        else:
            raise InstallerError("Malformed geodata: unsupported protobuf wire type.")
        yield number, wire_type, value


def _varint(value: int) -> bytes:
    encoded = bytearray()
    while value > 0x7F:
        encoded.append((value & 0x7F) | 0x80)
        value >>= 7
    encoded.append(value)
    return bytes(encoded)


def _wrap_entry(entry: bytes) -> bytes:
    return b"\x0a" + _varint(len(entry)) + entry


def _entry_code(entry: bytes) -> str:
    try:
        codes = [
            value.decode("utf-8")
            for number, wire_type, value in _fields(entry)
            if number == 1 and wire_type == 2 and isinstance(value, bytes)
        ]
    except UnicodeDecodeError as exc:
        raise InstallerError("Malformed geodata: category code is not UTF-8.") from exc
    if len(codes) != 1 or not codes[0]:
        raise InstallerError("Malformed geodata: category entry has no unique code.")
    return codes[0]


def _entry_count(entry: bytes, category_kind: str) -> int:
    nested_field = 2
    count = sum(
        1
        for number, wire_type, _ in _fields(entry)
        if number == nested_field and wire_type == 2
    )
    if count == 0:
        raise InstallerError(f"Geodata {category_kind} category '{_entry_code(entry)}' is empty.")
    return count


def extract_categories(data: bytes, categories: tuple[str, ...], kind: str) -> tuple[bytes, dict[str, int]]:
    """Keep only named Xray GeoSiteList/GeoIPList entries without altering them."""
    wanted = {name.casefold(): name for name in categories}
    found: dict[str, tuple[bytes, int]] = {}
    for number, wire_type, entry in _fields(data):
        if number != 1 or wire_type != 2 or not isinstance(entry, bytes):
            raise InstallerError(f"Malformed geodata: unexpected {kind} list field.")
        code = _entry_code(entry)
        key = code.casefold()
        if key in wanted:
            if key in found:
                raise InstallerError(f"Geodata contains duplicate category '{wanted[key]}'.")
            found[key] = (entry, _entry_count(entry, kind))
    missing = [category for category in categories if category.casefold() not in found]
    if missing:
        raise InstallerError(f"Geodata is missing required {kind} categories: {', '.join(missing)}.")
    output = b"".join(_wrap_entry(found[category.casefold()][0]) for category in categories)
    counts = {category: found[category.casefold()][1] for category in categories}
    return output, counts


def verify_checksum(data: bytes, sidecar: bytes, expected_filename: str) -> str:
    try:
        lines = [line.strip() for line in sidecar.decode("ascii").splitlines() if line.strip()]
    except UnicodeDecodeError as exc:
        raise InstallerError("Checksum file is not ASCII text.") from exc
    if len(lines) != 1:
        raise InstallerError("Checksum file must contain exactly one SHA-256 entry.")
    match = re.fullmatch(r"([0-9a-fA-F]{64})\s+[* ]?(.+)", lines[0])
    if not match:
        raise InstallerError("Checksum file does not contain a valid SHA-256 entry.")
    filename = PurePosixPath(match.group(2).strip()).name
    if filename != expected_filename:
        raise InstallerError("Checksum entry names a different file.")
    actual = hashlib.sha256(data).hexdigest()
    if not hmac.compare_digest(actual, match.group(1).lower()):
        raise InstallerError(f"SHA-256 verification failed for {expected_filename}.")
    return actual


def _download(url: str) -> bytes:
    request = urllib.request.Request(url, headers={"User-Agent": "Orhan-Ads-Installer"})
    try:
        with urllib.request.urlopen(request, timeout=60) as response:
            if response.status != 200:
                raise InstallerError(f"Download failed with HTTP {response.status}: {url}")
            return response.read()
    except InstallerError:
        raise
    except Exception as exc:
        raise InstallerError(f"Download failed for official geodata source: {exc}") from exc


def _atomic_write(path: Path, data: bytes, mode: int = 0o644) -> None:
    path.parent.mkdir(parents=True, exist_ok=True, mode=0o755)
    fd, temp_name = tempfile.mkstemp(prefix=f".{path.name}.", dir=path.parent)
    try:
        if hasattr(os, "fchmod"):
            os.fchmod(fd, mode)
        with os.fdopen(fd, "wb") as stream:
            stream.write(data)
            stream.flush()
            os.fsync(stream.fileno())
        os.chmod(temp_name, mode)
        os.replace(temp_name, path)
    except Exception:
        try:
            os.unlink(temp_name)
        except FileNotFoundError:
            pass
        raise


def extract_geodata(
    geosite_data: bytes, geosite_checksum: bytes, geoip_data: bytes, geoip_checksum: bytes
) -> tuple[bytes, bytes, dict[str, dict[str, int]]]:
    verify_checksum(geosite_data, geosite_checksum, "geosite.dat")
    verify_checksum(geoip_data, geoip_checksum, "geoip.dat")
    geosite, site_counts = extract_categories(geosite_data, GEOSITE_CATEGORIES, "geosite")
    geoip, ip_counts = extract_categories(geoip_data, GEOIP_CATEGORIES, "geoip")
    return geosite, geoip, {"geosite": site_counts, "geoip": ip_counts}


def refresh_geodata(output_dir: Path) -> dict[str, dict[str, int]]:
    site_data = _download(GEOSITE_URL)
    site_sum = _download(f"{GEOSITE_URL}.sha256sum")
    ip_data = _download(GEOIP_URL)
    ip_sum = _download(f"{GEOIP_URL}.sha256sum")
    geosite, geoip, counts = extract_geodata(site_data, site_sum, ip_data, ip_sum)
    _atomic_write(output_dir / "ads_geosite.dat", geosite)
    _atomic_write(output_dir / "telegram_geoip.dat", geoip)
    return counts


def validate_credentials(credentials: dict[str, object]) -> dict[str, object]:
    if not isinstance(credentials, dict):
        raise InstallerError("Proxy credentials must be a JSON object.")
    proxy_type = credentials.get("type", "socks5")
    if not isinstance(proxy_type, str) or proxy_type.casefold() not in {"socks5", "http"}:
        raise InstallerError("Proxy type must be 'socks5' or 'http'.")
    proxy_type = proxy_type.casefold()
    host = credentials.get("host")
    port = credentials.get("port")
    username = credentials.get("username")
    password = credentials.get("password")
    if not isinstance(host, str) or not host or len(host) > 253:
        raise InstallerError("Proxy host must be a non-empty hostname or IP address.")
    try:
        ipaddress.ip_address(host)
    except ValueError:
        if not re.fullmatch(
            r"(?i)(?=.{1,253}\Z)(?:[a-z0-9](?:[a-z0-9-]{0,61}[a-z0-9])?)(?:\.(?:[a-z0-9](?:[a-z0-9-]{0,61}[a-z0-9])?))*",
            host,
        ):
            raise InstallerError("Proxy host must be a valid hostname or IP address.")
    if isinstance(port, str) and port.isdecimal():
        port = int(port)
    if not isinstance(port, int) or isinstance(port, bool) or not 1 <= port <= 65535:
        raise InstallerError("Proxy port must be an integer from 1 to 65535.")
    if not isinstance(username, str) or not username or len(username.encode("utf-8")) > 255:
        raise InstallerError("Proxy username must be 1 to 255 UTF-8 bytes.")
    if not isinstance(password, str) or not password or len(password.encode("utf-8")) > 255:
        raise InstallerError("Proxy password must be 1 to 255 UTF-8 bytes.")
    if any(ord(char) < 32 or ord(char) == 127 for char in username + password):
        raise InstallerError("Proxy username and password cannot contain control characters.")
    return {
        "type": proxy_type,
        "host": host,
        "port": port,
        "username": username,
        "password": password,
    }


def _read_credentials(path: Path) -> dict[str, object]:
    if path.is_symlink():
        raise InstallerError("Proxy credentials file cannot be a symbolic link.")
    if os.name == "posix" and stat.S_IMODE(path.stat().st_mode) & 0o077:
        raise InstallerError("Proxy credentials file must be accessible only to root (mode 600).")
    try:
        return validate_credentials(json.loads(path.read_text(encoding="utf-8")))
    except (OSError, json.JSONDecodeError) as exc:
        raise InstallerError("Cannot read proxy credentials file.") from exc


def _load_template(database: Path) -> tuple[sqlite3.Connection, dict[str, object]]:
    if not database.is_file():
        raise InstallerError(f"3x-ui database not found: {database}")
    connection = sqlite3.connect(database)
    try:
        row = connection.execute(
            "SELECT value FROM settings WHERE key = ?", ("xrayTemplateConfig",)
        ).fetchone()
    except sqlite3.Error as exc:
        connection.close()
        raise InstallerError("The database does not contain the expected 3x-ui settings table.") from exc
    if row is None:
        connection.close()
        raise InstallerError("The 3x-ui database has no xrayTemplateConfig setting yet.")
    try:
        template = json.loads(row[0])
    except (TypeError, json.JSONDecodeError) as exc:
        connection.close()
        raise InstallerError("The stored xrayTemplateConfig is not valid JSON.") from exc
    if not isinstance(template, dict):
        connection.close()
        raise InstallerError("The stored xrayTemplateConfig must be a JSON object.")
    return connection, template


def _private_rule(rule: object) -> bool:
    if not isinstance(rule, dict) or rule.get("outboundTag") != "blocked":
        return False
    values = rule.get("ip", [])
    return isinstance(values, list) and any(
        isinstance(value, str) and "private" in value.casefold() for value in values
    )


def _bittorrent_rule(rule: object) -> bool:
    if not isinstance(rule, dict) or rule.get("outboundTag") != "blocked":
        return False
    values = rule.get("protocol", [])
    return isinstance(values, list) and any(
        isinstance(value, str) and value.casefold() == "bittorrent" for value in values
    )


def _managed_route(rule: object) -> bool:
    if not isinstance(rule, dict):
        return False
    domains = rule.get("domain", [])
    ips = rule.get("ip", [])
    managed_domains = {
        "ext:ads_geosite.dat:social",
        "ext:ads_geosite.dat:telegram",
        "ext:ads_geosite.dat:CATEGORY-ADS-ALL",
    }
    return (
        rule.get("outboundTag") in {"blocked", "ads-proxy"}
        and isinstance(domains, list)
        and any(value in managed_domains for value in domains if isinstance(value, str))
    ) or (
        rule.get("outboundTag") == "blocked"
        and isinstance(ips, list)
        and any(value == "ext:telegram_geoip.dat:telegram" for value in ips if isinstance(value, str))
    )


def prepare_template(template: dict[str, object], credentials: dict[str, object]) -> dict[str, object]:
    credentials = validate_credentials(credentials)
    outbounds = template.get("outbounds")
    routing = template.get("routing")
    if not isinstance(outbounds, list) or not isinstance(routing, dict):
        raise InstallerError("The Xray template must contain outbounds and routing objects.")
    rules = routing.get("rules")
    if not isinstance(rules, list):
        raise InstallerError("The Xray template routing.rules must be an array.")
    if not any(_private_rule(rule) for rule in rules):
        raise InstallerError("Refusing to proceed: the Xray template lacks its private-IP block rule.")
    if not any(_bittorrent_rule(rule) for rule in rules):
        raise InstallerError("Refusing to proceed: the Xray template lacks its BitTorrent block rule.")

    tags: dict[str, dict[str, object]] = {}
    for outbound in outbounds:
        if not isinstance(outbound, dict):
            raise InstallerError("The Xray template contains an invalid outbound.")
        tag = outbound.get("tag")
        if tag is not None and not isinstance(tag, str):
            raise InstallerError("The Xray template contains an outbound with an invalid tag.")
        if tag in {"direct", "ads-proxy", "blocked"}:
            if tag in tags:
                raise InstallerError(f"The Xray template contains duplicate outbound tag '{tag}'.")
            tags[tag] = outbound

    direct = tags.get("direct")
    if direct is None:
        direct = {"protocol": "freedom", "settings": {}, "tag": "direct"}
    elif direct.get("protocol") != "freedom":
        raise InstallerError("The existing 'direct' outbound is not a freedom outbound.")
    if credentials["type"] == "http":
        ads_proxy = {
            "protocol": "http",
            "settings": {
                "servers": [
                    {
                        "address": credentials["host"],
                        "port": credentials["port"],
                        "users": [{"user": credentials["username"], "pass": credentials["password"]}],
                    }
                ]
            },
            "tag": "ads-proxy",
        }
    else:
        ads_proxy = {
            "protocol": "socks",
            "settings": {
                "address": credentials["host"],
                "port": credentials["port"],
                "user": credentials["username"],
                "pass": credentials["password"],
            },
            "tag": "ads-proxy",
        }
    blocked = {"protocol": "blackhole", "settings": {}, "tag": "blocked"}
    preserved = [
        outbound
        for outbound in outbounds
        if isinstance(outbound, dict) and outbound.get("tag") not in {"direct", "ads-proxy", "blocked"}
    ]
    template["outbounds"] = [direct, ads_proxy, blocked, *preserved]

    original_rules = [rule for rule in rules if not _managed_route(rule)]
    safe_prefix = [
        index
        for index, rule in enumerate(original_rules)
        if _private_rule(rule)
        or _bittorrent_rule(rule)
        or (isinstance(rule, dict) and rule.get("outboundTag") == "api")
    ]
    insert_at = max(safe_prefix, default=-1) + 1
    policy_rules = [
        {
            "type": "field",
            "domain": ["ext:ads_geosite.dat:social"],
            "outboundTag": "blocked",
        },
        {
            "type": "field",
            "domain": ["ext:ads_geosite.dat:telegram"],
            "outboundTag": "blocked",
        },
        {
            "type": "field",
            "ip": ["ext:telegram_geoip.dat:telegram"],
            "outboundTag": "blocked",
        },
        {
            "type": "field",
            "domain": ["ext:ads_geosite.dat:CATEGORY-ADS-ALL"],
            "outboundTag": "ads-proxy",
        },
    ]
    routing["rules"] = original_rules[:insert_at] + policy_rules + original_rules[insert_at:]
    return template


def prepare_from_database(database: Path, credentials_path: Path, output: Path) -> None:
    connection, template = _load_template(database)
    connection.close()
    result = prepare_template(template, _read_credentials(credentials_path))
    _atomic_write(output, (json.dumps(result, indent=2, ensure_ascii=False) + "\n").encode(), 0o600)


def _sniffing_json(raw: object) -> str:
    if raw is None or raw == "":
        sniffing: dict[str, object] = {}
    else:
        try:
            sniffing = json.loads(raw) if isinstance(raw, str) else {}
        except json.JSONDecodeError as exc:
            raise InstallerError("An inbound has invalid sniffing JSON; database was not changed.") from exc
        if not isinstance(sniffing, dict):
            raise InstallerError("An inbound sniffing value must be a JSON object; database was not changed.")
    sniffing.update({"enabled": True, "destOverride": ["http", "tls", "quic"], "routeOnly": True})
    return json.dumps(sniffing, separators=(",", ":"), ensure_ascii=False)


def apply_template(database: Path, candidate: Path) -> int:
    try:
        template = json.loads(candidate.read_text(encoding="utf-8"))
    except (OSError, json.JSONDecodeError) as exc:
        raise InstallerError("Cannot read validated candidate Xray template.") from exc
    if not isinstance(template, dict):
        raise InstallerError("Validated candidate Xray template must be a JSON object.")
    serialized = json.dumps(template, separators=(",", ":"), ensure_ascii=False)
    connection = sqlite3.connect(database, timeout=30)
    try:
        connection.execute("BEGIN IMMEDIATE")
        cursor = connection.execute(
            "UPDATE settings SET value = ? WHERE key = ?", (serialized, "xrayTemplateConfig")
        )
        if cursor.rowcount != 1:
            raise InstallerError("Expected exactly one xrayTemplateConfig row; database was not changed.")
        tables = {
            row[0]
            for row in connection.execute("SELECT name FROM sqlite_master WHERE type='table'")
        }
        sniffed = 0
        if "inbounds" in tables:
            columns = {row[1] for row in connection.execute("PRAGMA table_info(inbounds)")}
            if {"id", "sniffing"}.issubset(columns):
                rows = connection.execute("SELECT id, sniffing FROM inbounds").fetchall()
                for inbound_id, value in rows:
                    connection.execute(
                        "UPDATE inbounds SET sniffing = ? WHERE id = ?",
                        (_sniffing_json(value), inbound_id),
                    )
                    sniffed += 1
            elif "inbounds" in tables:
                raise InstallerError("The inbounds table does not have the expected sniffing column.")
        connection.commit()
        return sniffed
    except Exception:
        connection.rollback()
        raise
    finally:
        connection.close()


def backup_database(database: Path, backup_dir: Path, template_output: Path) -> Path:
    connection, template = _load_template(database)
    connection.close()
    backup_dir.mkdir(parents=True, exist_ok=True, mode=0o700)
    os.chmod(backup_dir, 0o700)
    stamp = datetime.now(timezone.utc).strftime("%Y%m%dT%H%M%S%fZ")
    backup_path = backup_dir / f"x-ui-{stamp}.db"
    if backup_path.exists():
        raise InstallerError("Refusing to overwrite an existing database backup.")
    try:
        source = sqlite3.connect(database)
        destination = sqlite3.connect(backup_path)
        try:
            source.backup(destination)
            destination.commit()
        finally:
            destination.close()
            source.close()
    except Exception:
        try:
            backup_path.unlink()
        except FileNotFoundError:
            pass
        raise
    os.chmod(backup_path, 0o600)
    _atomic_write(template_output, (json.dumps(template, indent=2, ensure_ascii=False) + "\n").encode(), 0o600)
    return backup_path


def preflight(os_id: str, euid: int, paths: list[Path], service_present: bool) -> None:
    if euid != 0:
        raise InstallerError("Run this installer as root (sudo).")
    if os_id != "ubuntu":
        raise InstallerError("Only Ubuntu is supported; no system changes were made.")
    existing = [str(path) for path in paths if path.exists() or path.is_symlink()]
    if service_present or existing:
        locations = ", ".join(existing) if existing else "an existing x-ui systemd service"
        raise InstallerError(f"Existing 3x-ui installation detected at {locations}; refusing to overwrite it.")


def validate_existing_database(database: Path) -> None:
    """Reject existing installations whose database layout cannot be safely updated."""
    if not database.is_file() or database.is_symlink():
        raise InstallerError("Existing Sanaei installation has no regular x-ui database.")
    try:
        connection = sqlite3.connect(f"file:{database}?mode=ro", uri=True)
        try:
            tables = {
                row[0]
                for row in connection.execute("SELECT name FROM sqlite_master WHERE type='table'")
            }
            if not {"settings", "inbounds"}.issubset(tables):
                raise InstallerError(
                    "Existing 3x-ui database schema is unsupported (settings/inbounds tables required)."
                )
            settings_columns = {
                row[1] for row in connection.execute("PRAGMA table_info(settings)")
            }
            inbound_columns = {
                row[1] for row in connection.execute("PRAGMA table_info(inbounds)")
            }
            if not {"key", "value"}.issubset(settings_columns) or not {
                "id",
                "sniffing",
            }.issubset(inbound_columns):
                raise InstallerError(
                    "Existing 3x-ui database schema is unsupported (expected settings and inbound columns)."
                )
            row = connection.execute(
                "SELECT value FROM settings WHERE key = ?", ("xrayTemplateConfig",)
            ).fetchone()
            if row is None:
                raise InstallerError(
                    "Existing installation has no xrayTemplateConfig; refusing unsupported layout."
                )
            try:
                template = json.loads(row[0])
            except (TypeError, json.JSONDecodeError) as exc:
                raise InstallerError(
                    "Existing installation has invalid xrayTemplateConfig JSON."
                ) from exc
            if not isinstance(template, dict):
                raise InstallerError(
                    "Existing installation has an unsupported xrayTemplateConfig value."
                )
        finally:
            connection.close()
    except sqlite3.Error as exc:
        raise InstallerError(f"Cannot read existing 3x-ui database safely: {exc}") from exc


def validate_existing_installation(
    panel_dir: Path, database: Path, service_unit: Path, xray_name: str
) -> None:
    """Validate the stable Sanaei filesystem, service, and database layout."""
    if panel_dir.is_symlink() or not panel_dir.is_dir():
        raise InstallerError("Existing Sanaei panel directory is missing or is a symbolic link.")
    required = (
        panel_dir / "x-ui",
        panel_dir / "x-ui.sh",
        panel_dir / "bin" / xray_name,
        panel_dir / "bin" / "geoip.dat",
        panel_dir / "bin" / "geosite.dat",
    )
    for path in required:
        if path.is_symlink() or not path.is_file() or path.stat().st_size == 0:
            raise InstallerError(
                f"Existing Sanaei installation is missing a supported regular file: {path.name}."
            )
    for path in required[:3]:
        if not os.access(path, os.X_OK):
            raise InstallerError(f"Existing Sanaei executable is not executable: {path.name}.")
    if not service_unit.is_file():
        raise InstallerError("Existing x-ui systemd service unit is unavailable.")
    try:
        service_text = service_unit.read_text(encoding="utf-8")
    except (OSError, UnicodeDecodeError) as exc:
        raise InstallerError("Cannot read the existing x-ui systemd service unit.") from exc
    expected_binary = re.escape(str(panel_dir / "x-ui"))
    if not re.search(rf"(?m)^ExecStart=(?:.*\s)?{expected_binary}(?:\s|$)", service_text):
        raise InstallerError("Existing x-ui service does not execute the expected Sanaei panel binary.")
    validate_existing_database(database)


def write_credentials(
    path: Path, host: str, port: str, username: str, password: str, proxy_type: str = "socks5"
) -> None:
    credentials = validate_credentials(
        {"type": proxy_type, "host": host, "port": port, "username": username, "password": password}
    )
    _atomic_write(path, (json.dumps(credentials, ensure_ascii=False) + "\n").encode(), 0o600)


def prompt_credentials(path: Path) -> None:
    proxy_type = input("Proxy type (socks5/http): ").strip().casefold()
    host = input("Proxy host (domain or IP): ").strip()
    port = input("Proxy port: ").strip()
    username = input("Proxy username: ")
    password = getpass.getpass("Proxy password (hidden): ")
    write_credentials(path, host, port, username, password, proxy_type)


def generate_panel_credentials(path: Path) -> None:
    alphabet = "abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789"
    username = "".join(secrets.choice(alphabet) for _ in range(12))
    password = "".join(secrets.choice(alphabet) for _ in range(32))
    content = f"XUI_USERNAME={username}\nXUI_PASSWORD={password}\n"
    _atomic_write(path, content.encode("ascii"), 0o600)


def verify_file(path: Path, checksum: Path) -> str:
    return verify_checksum(path.read_bytes(), checksum.read_bytes(), path.name)


def command_parser() -> argparse.ArgumentParser:
    parser = argparse.ArgumentParser(description=__doc__)
    sub = parser.add_subparsers(dest="command", required=True)

    check = sub.add_parser("preflight")
    check.add_argument("--os-id", required=True)
    check.add_argument("--euid", required=True, type=int)
    check.add_argument("--path", action="append", type=Path, default=[])
    check.add_argument("--service-present", action="store_true")

    verify = sub.add_parser("verify-file")
    verify.add_argument("--file", required=True, type=Path)
    verify.add_argument("--checksum", required=True, type=Path)

    prompt = sub.add_parser("prompt-credentials")
    prompt.add_argument("--output", required=True, type=Path)

    panel = sub.add_parser("generate-panel-credentials")
    panel.add_argument("--output", required=True, type=Path)

    refresh = sub.add_parser("refresh-geodata")
    refresh.add_argument("--output-dir", required=True, type=Path)

    prepare = sub.add_parser("prepare-template")
    prepare.add_argument("--db", required=True, type=Path)
    prepare.add_argument("--credentials", required=True, type=Path)
    prepare.add_argument("--output", required=True, type=Path)

    backup = sub.add_parser("backup-db")
    backup.add_argument("--db", required=True, type=Path)
    backup.add_argument("--backup-dir", required=True, type=Path)
    backup.add_argument("--template-output", required=True, type=Path)

    existing = sub.add_parser("validate-existing")
    existing.add_argument("--root", required=True, type=Path)
    existing.add_argument("--db", required=True, type=Path)
    existing.add_argument("--service-unit", required=True, type=Path)
    existing.add_argument("--xray-name", required=True)

    apply = sub.add_parser("apply-template")
    apply.add_argument("--db", required=True, type=Path)
    apply.add_argument("--candidate", required=True, type=Path)
    return parser


def main(argv: list[str] | None = None) -> int:
    args = command_parser().parse_args(argv)
    try:
        if args.command == "preflight":
            preflight(args.os_id, args.euid, args.path, args.service_present)
        elif args.command == "verify-file":
            print(f"SHA-256 verified: {verify_file(args.file, args.checksum)}")
        elif args.command == "prompt-credentials":
            prompt_credentials(args.output)
        elif args.command == "generate-panel-credentials":
            generate_panel_credentials(args.output)
            print(f"Generated root-only panel credentials: {args.output}")
        elif args.command == "refresh-geodata":
            counts = refresh_geodata(args.output_dir)
            for group, values in counts.items():
                for category, count in values.items():
                    print(f"Verified {group} category {category}: {count} entries")
        elif args.command == "prepare-template":
            prepare_from_database(args.db, args.credentials, args.output)
            print("Prepared Xray candidate; credentials are not displayed.")
        elif args.command == "backup-db":
            path = backup_database(args.db, args.backup_dir, args.template_output)
            print(f"Database backup: {path}")
        elif args.command == "validate-existing":
            validate_existing_installation(args.root, args.db, args.service_unit, args.xray_name)
            print("Existing Sanaei installation structure is supported.")
        elif args.command == "apply-template":
            sniffed = apply_template(args.db, args.candidate)
            print(f"Applied template; enabled sniffing on {sniffed} existing inbound(s).")
        return 0
    except InstallerError as exc:
        print(f"ERROR: {exc}", file=sys.stderr)
        return 1
    except OSError as exc:
        print(f"ERROR: filesystem operation failed: {exc}", file=sys.stderr)
        return 1
    except sqlite3.Error as exc:
        print(f"ERROR: database operation failed: {exc}", file=sys.stderr)
        return 1


if __name__ == "__main__":
    raise SystemExit(main())
