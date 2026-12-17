# نصب خودکار Sanaei 3x-ui همراه با مسیریابی تبلیغات و مسدودسازی شبکه‌های اجتماعی

این مخزن برای نصب روی **Ubuntu تازه و بدون نصب قبلی 3x-ui** است. نصب‌گر، آخرین نسخهٔ پایدار و رسمی Sanaei 3x-ui را دریافت می‌کند، تنظیمات خروجی Xray را می‌سازد و مسیرهای تبلیغات، شبکه‌های اجتماعی و Telegram را تنظیم می‌کند. این پروژه GitHub Actions ندارد و چیزی را روی سرور دیگری اجرا نمی‌کند.

> نصب‌گر فقط برای سرور جدید است. اگر سرویس یا فایل‌های 3x-ui از قبل وجود داشته باشند، بدون توقف سرویس و بدون بازنویسی متوقف می‌شود. هیچ‌یک از فایل‌های این مخزن را روی سرور تولیدی فعلی اجرا نکنید.

## پیش‌نیازها و اجرای امن

- Ubuntu با systemd، دسترسی root و اتصال HTTPS به GitHub لازم است.
- معماری‌های منتشرشده توسط نسخهٔ رسمی 3x-ui پشتیبانی می‌شوند. اگر نسخهٔ رسمی برای معماری سرور asset نداشته باشد، نصب متوقف می‌شود.
- نام کاربری و گذرواژهٔ SOCKS5 را از ارائه‌دهندهٔ پراکسی بگیرید. این پراکسی باید برای اتصال‌های TCP قابل‌دسترسی باشد.
- مخزن را کامل دریافت و اسکریپت را پیش از اجرا بازبینی کنید؛ دستور زیر به‌جای اجرای مستقیم محتوای دانلودشده در pipe، clone را جداگانه انجام می‌دهد:

```bash
sudo apt-get update
sudo apt-get install -y git
git clone --depth 1 https://github.com/alirezaaazrezaz/Orhan-Ads-Installer.git
cd Orhan-Ads-Installer
less install.sh
sudo bash install.sh
```

نصب‌گر پیش از هر تغییرِ مربوط به 3x-ui، Ubuntu/root و نبود نصب قبلی را بررسی می‌کند. سپس ابزارهای لازم را نصب می‌کند، آخرین release پایدار رسمی `MHSanaei/3x-ui` را از GitHub API پیدا می‌کند و SHA-256 asset را با sidecar همان release تطبیق می‌دهد. checksum مفقود، بدفرمت یا نامنطبق باعث توقف نصب می‌شود. نصب‌کننده باینری رسمی را مستقیماً از release استخراج می‌کند؛ اسکریپت نصب ناشناس یا installer دیگری را اجرا نمی‌کند.

## ورودی‌های نصب و نگهداری رازها

هنگام اجرا از شما خواسته می‌شود:

| ورودی | کاربرد |
|---|---|
| میزبان SOCKS5 | نام دامنه یا IP سرور پراکسی |
| پورت SOCKS5 | عدد ۱ تا ۶۵۵۳۵ |
| نام کاربری | احراز هویت SOCKS |
| گذرواژه | هنگام واردکردن نمایش داده نمی‌شود |

ورودی‌ها اعتبارسنجی می‌شوند. گذرواژه در آرگومان shell، خروجی نصب یا log چاپ نمی‌شود. اطلاعات پراکسی در `/etc/x-ui/egress-credentials.json` و اطلاعات ورود پنل در `/etc/x-ui/install-result.env` با دسترسی root-only نگهداری می‌شوند. برای خواندن اطلاعات پنل:

```bash
sudo cat /etc/x-ui/install-result.env
```

برای دیدن پورت و نشانی پنل، `sudo x-ui settings` را اجرا کنید.

پیکربندی Xray برای اتصال به SOCKS ناچار است گذرواژه را در تنظیمات پنل نگه دارد؛ بنابراین دسترسی فایل SQLite در `/etc/x-ui/x-ui.db` نیز باید محدود به root بماند.

## سیاست مسیریابی

نصب‌گر فقط `xrayTemplateConfig` و فیلد sniffing اینباندهای موجود را به‌روزرسانی می‌کند؛ سایر routeها و outboundهای قالب حفظ می‌شوند. outbound مستقیم موجود اول باقی می‌ماند تا ترافیک مجاز و معمولی مستقیم برود.

1. `social` و `telegram` در geosite و محدوده‌های IP دستهٔ Telegram به `blocked` (blackhole) می‌روند.
2. پس از قواعد social/Telegram، `CATEGORY-ADS-ALL` از Chocolate4U به `ads-proxy` (SOCKS5) می‌رود.
3. باقی ترافیک از `direct` استفاده می‌کند.
4. قواعد پیش‌فرض Sanaei برای IPهای private و BitTorrent قبل از قواعد جدید باقی می‌مانند. نصب‌گر اگر هرکدام از این دو محافظ در قالب نصب‌شده وجود نداشته باشد، از اعمال تنظیمات خودداری می‌کند.

دادهٔ `social` در README مخزن Chocolate4U برای Facebook، Instagram، WhatsApp، Twitter، LinkedIn، MySpace، Pinterest، Tumblr، Reddit، TikTok و Clubhouse فهرست شده است و **Telegram را در این دسته ندارد**. به همین دلیل نصب‌گر Telegram را جداگانه می‌گیرد: دامنه‌های `telegram` از geosite و محدوده‌های IP دستهٔ `telegram` از geoip همان انتشار Chocolate4U. فایل سفارشی geosite فقط دسته‌های `CATEGORY-ADS-ALL`، `social` و `telegram` را دارد؛ فایل سفارشی geoip فقط `telegram` را. برای سازگاری با محافظ‌های پیش‌فرض پنل مانند `geoip:private`، فایل‌های پایهٔ `geoip.dat` و `geosite.dat` که همراه release رسمی Sanaei آمده‌اند نیز بدون تغییر در کنار این دو فایل کپی می‌شوند. checksum assetهای Chocolate4U از sidecar همان شاخهٔ `release` گرفته و SHA-256 پیش از استخراج کنترل می‌شود؛ category مفقود یا checksum نامعتبر موجب توقف می‌شود.

این سیاست بازرسی کامل محتوای کاربر را انجام نمی‌دهد و فقط دامنه/IPهای داخل فهرست‌های منبع را تطبیق می‌دهد. دامنه‌ای که در فهرست نیست، اتصال مستقیم با IP، DNS رمزگذاری‌شده یا روش‌های پنهان‌کردن نام مقصد ممکن است قابل‌شناسایی نباشد. به‌روزرسانی فهرست‌ها نیز تضمین نمی‌کند هر سرویس اجتماعی یا تبلیغاتی در همهٔ زمان‌ها پوشش داده شود.

### UDP، QUIC و sniffing

- Xray SOCKS outbound در نسخهٔ جاری تنظیم UDP ندارد و اتصالش TCP است؛ این نصب‌گر UDP را فعال یا پشتیبانی‌شده فرض نمی‌کند. اگر پراکسی UDP ASSOCIATE را رد کند، UDP از آن عبور نخواهد کرد. در نتیجه قانون دامنه‌ای برای QUIC ممکن است مقصد را شناسایی کند، اما SOCKS TCP-only مسیر UDP/QUIC را عبور نمی‌دهد.
- برای اینباندهای موجود، نصب‌گر `http`, `tls`, `quic` را با `routeOnly: true` فعال می‌کند تا دامنهٔ شناسایی‌شده برای route استفاده شود، بدون آنکه مقصد اتصال را تغییر دهد.
- بررسی کد/قالب رسمی 3x-ui نشان می‌دهد sniffing هر inbound جداگانه در رکورد inbound نگهداری می‌شود؛ `xrayTemplateConfig` تنظیم پیش‌فرضی ندارد که خودکار به inboundهای بعدی منتقل شود. برای inbound جدید، sniffing را در فرم همان inbound فعال کنید. اگر inbound جدید قبلاً ساخته شده، اجرای `sudo bash scripts/configure-socks.sh` تنظیمات پراکسی را دوباره می‌گیرد و sniffing را برای همهٔ inboundهای موجود اعمال می‌کند.

## پشتیبان‌گیری و اعتبارسنجی

قبل از تغییر دیتابیس، یک نسخهٔ root-only از `/etc/x-ui/x-ui.db` و JSON مقدار `xrayTemplateConfig` در `/etc/x-ui/backups/` ذخیره می‌شود. candidate با باینری Xray همراه Sanaei و `xray run -test` بررسی می‌شود؛ سپس در تراکنش SQLite اعمال می‌شود، سرویس راه‌اندازی می‌شود و فایل runtime تولیدشده نیز دوباره با Xray بررسی می‌شود. اگر بررسی یا راه‌اندازی نهایی شکست بخورد، نصب‌گر نسخهٔ قبلی دیتابیس را بازیابی می‌کند و خطا را گزارش می‌دهد.

برای بازیابی، نام دقیق فایل دیتابیس را از `/etc/x-ui/backups/` بردارید و `BACKUP_NAME` را با نام فایل بدون پسوند `.db` جایگزین کنید:

```bash
BACKUP_NAME='x-ui-20261217T061300123456Z'
sudo systemctl stop x-ui
sudo install -o root -g root -m 0600 "/etc/x-ui/backups/${BACKUP_NAME}.db" /etc/x-ui/x-ui.db
sudo systemctl start x-ui
```

اگر لازم است تنظیمات خاموش‌کردن اجتماعی یا تبلیغات را نیز کنار بگذارید، نسخهٔ پشتیبان template مربوط به همان زمان را فقط پس از بازیابی دیتابیس بررسی و از پنل به‌عنوان `xrayTemplateConfig` بازگردانید. فایل‌های geodata پشتیبان به‌روزرسانی نیز در زیرشاخهٔ `geodata-*` ذخیره می‌شوند.

## تغییر SOCKS و به‌روزرسانی geodata

برای تغییر میزبان، پورت یا اطلاعات احراز هویت پراکسی، از خود سرور اجرا کنید:

```bash
sudo bash scripts/configure-socks.sh
```

این ابزار سرویس را موقتاً متوقف می‌کند، از دیتابیس و template پشتیبان می‌گیرد، ورودی‌ها را اعتبارسنجی و candidate را با Xray امتحان می‌کند؛ فقط پس از موفقیت آن را اعمال و سرویس را دوباره بررسی می‌کند. در صورت شکست، تنظیم قبلی بازمی‌گردد.

برای دریافت آخرین geodata رسمی Chocolate4U و استخراج همان دسته‌های لازم:

```bash
sudo bash scripts/update-geodata.sh
```

checksum باید از همان انتشار دریافت شود و معتبر باشد. نبودن یا mismatch checksum به‌معنای توقف است، نه ردشدن از بررسی. فایل‌های قبلی پیش از جایگزینی در `/etc/x-ui/backups/geodata-*` نگهداری می‌شوند. ابزار، geodata جدید را با Xray می‌آزماید، سپس اتمیک جایگزین می‌کند و سرویس را دوباره بررسی می‌کند.

به‌روزرسانی خود Sanaei را از ابزار رسمی نصب‌شده انجام دهید:

```bash
sudo x-ui update
```

سپس وضعیت سرویس را بررسی کنید؛ drop-in مسیر assetهای سفارشی در `/etc/systemd/system/x-ui.service.d/20-egress-assets.conf` قرار دارد و فایل‌های geodata در `/opt/xui-egress` نگهداری می‌شوند. در صورت تغییر یا خرابی تنظیمات SOCKS، `configure-socks.sh` را اجرا کنید. هیچ‌یک از این فرمان‌ها روی سرور اجرا نمی‌شوند مگر اینکه مدیر سرور آن‌ها را صریحاً اجرا کند.

## منابع رسمی

- [MHSanaei/3x-ui releases](https://github.com/MHSanaei/3x-ui/releases)
- [Chocolate4U/Iran-v2ray-rules README و تعریف دسته‌ها](https://github.com/Chocolate4U/Iran-v2ray-rules/blob/release/README.md)
- [Chocolate4U release assets](https://github.com/Chocolate4U/Iran-v2ray-rules/tree/release)
- [فهرست دامنه‌های Telegram در v2fly/domain-list-community](https://github.com/v2fly/domain-list-community/blob/master/data/telegram)
- [Xray-core فرمت geodata و تنظیمات SOCKS](https://github.com/XTLS/Xray-core/blob/main/common/geodata/geodat.proto)
