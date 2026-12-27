# rpi-gateway — Raspberry Pi 5 Gateway

Sada Bash skriptů pro konfiguraci Raspberry Pi 5 s Ubuntu Serverem jako síťové gateway/router zařízení mezi kabelovou LAN a Wi-Fi WAN.

Repository: <https://github.com/vlastislavkrcmar/rpi-gateway>

Projekt konfiguruje:

- administrátorský účet a SSH přístup,
- persistentní názvy LAN/WLAN rozhraní,
- statickou LAN IPv4 adresu a Wi-Fi WAN pomocí Netplanu,
- priority více Wi-Fi sítí pomocí komentářů v Netplanu a samostatné systemd služby,
- interní DNS search domain,
- IPv4 forwarding a NAT pomocí nftables,
- host firewall s výchozí INPUT `policy drop`,
- omezení administrativního SSH přístupu pouze na LAN,
- DHCPv4 server pomocí Kea,
- Kea DHCP-DDNS (D2),
- interní autoritativní a rekurzivní DNS pomocí BIND,
- dynamické DNS aktualizace Kea -> D2 -> BIND pomocí TSIG,
- synchronizaci času pomocí Chrony potřebnou pro spolehlivou DNSSEC validaci,
- volitelný každodenní restart pomocí systemd timeru,
- servisní opravu poškozeného stavu APT/dpkg.

> [!IMPORTANT]
> Skripty mění síťovou konfiguraci, firewall, DHCP, DNS, uživatelské účty a systemd služby. Síťové změny mohou přerušit existující spojení. Před spuštěním zkontrolujte obsah skriptů a zajistěte možnost obnovy konfigurace.

---

## Cílová platforma

Primární cílová platforma:

- Raspberry Pi 5
- Ubuntu Server
- Bash
- systemd
- systemd-networkd
- Netplan
- nftables
- sysctl
- Kea DHCP
- BIND 9
- Chrony

Skripty předpokládají spuštění s právy `root`, typicky:

```bash
sudo ./script-name.sh
```

### Přenositelnost mezi distribucemi a procesorovými architekturami

Přestože je projekt vyvíjen a provozován na Raspberry Pi 5 s procesorem ARM a Ubuntu Serverem, **dlouhodobým cílem je psát Bash skripty co nejuniverzálněji pro Debian a Ubuntu, a to jak na ARM (`arm64`), tak na x86-64 (`amd64`)**. Volba procesorové architektury nemá být běžnou součástí instalační logiky: odpovídající binární balíčky má vybírat **APT z repozitářů cílové distribuce**.

- Přednost mají distribuční balíčky instalované přes `apt`, nikoli ručně stahované binární soubory pro konkrétní CPU.
- Nevytvářet větve podle `uname -m` nebo typu Raspberry Pi, pokud to nevyžaduje prokazatelná hardwarová závislost.
- Odlišnosti Debianu a Ubuntu (dostupnost balíčků, názvy služeb a účtů, systémové cesty, AppArmor, Netplan či generované systemd jednotky) ověřovat podle skutečné cílové instalace, nikoli odvozovat pouze z procesorové architektury.
- Raspberry Pi specifika ponechat jen tam, kde jsou nezbytná. Zejména síťové rozhraní `eth0`/`wlan0`, Wi-Fi WAN a Netplan zůstávají předpoklady **současné gateway konfigurace**, nikoli univerzální vlastnosti všech počítačů s Debianem nebo Ubuntu.

**Stav podpory:** Ověřené provozní nasazení se vztahuje na konkrétní Raspberry Pi s Ubuntu Serverem. Přenositelnost na obecný Debian nebo x86-64 je návrhový požadavek pro další vývoj, **nikoli již potvrzená kompatibilita**.

---

## Síťová architektura

Typická konfigurace:

```text
Internet / Wi-Fi AP
        |
      wlan0
   DHCPv4 client
        |
+-----------------------+
| Raspberry Pi 5        |
|                       |
| nftables NAT/filter   |
| Kea DHCPv4            |
| Kea DHCP-DDNS (D2)    |
| BIND                  |
| Chrony                |
+-----------------------+
        |
       eth0
   static IPv4 /24
        |
       LAN
```

DNS a DHCP integrace (automatické DNS aktualizace se po instalaci BINDu zapínají ručně):

```text
LAN client
    |
    +--> Kea DHCPv4
    |       |
    |       +--> Kea D2
    |               |
    |               +-- TSIG --> BIND authoritative DNS
    |
    +--> BIND recursive DNS
                    |
                    +--> external DNS forwarder
```

### Netplan jako zdroj síťové konfigurace

`configure-network.sh` vytváří deklarativní síťovou konfiguraci. Kea a BIND neparsují její YAML přímo; čtou výslednou sloučenou konfiguraci prostřednictvím `netplan get`. Výjimkou jsou Wi-Fi priority: `configure-wifi-priority.sh` instaluje pomocný skript, který záměrně čte projektové komentáře `rpi-wpa-priority` z `/etc/netplan/60-rpi-gateway.yaml`. Netplan tyto komentáře sám nevyhodnocuje.

```text
configure-network.sh
        |
        | zapisuje konfiguraci
        v
/etc/netplan/*.yaml
        |
        | Netplan sloučí a interpretuje
        v
     netplan get
       /       \
      /         \
Kea DHCP       BIND
IP + domain    IP + domain
```

Tento přístup má několik výhod:

- Kea ani BIND nejsou závislé na pořadí řádků v YAML,
- nejsou závislé na konkrétním souboru `60-rpi-gateway.yaml`,
- Netplan před vrácením hodnot sloučí všechny aktivní `/etc/netplan/*.yaml`,
- běžná ruční změna formátování YAML neovlivní čtení hodnot,
- LAN IPv4 adresa a interní DNS doména mají jeden deklarativní zdroj pravdy.

Kea a BIND používají zejména:

```bash
netplan get ethernets.eth0.addresses
netplan get ethernets.eth0.nameservers.search
```

`configure-nat-gateway.sh` a `configure-firewall.sh` jsou záměrně odlišné od Kea a BINDu. Před okamžitou aplikací nftables pravidel čtou skutečný runtime stav pomocí `ip`, protože potřebují vědět, jaká rozhraní a LAN adresa jsou právě aktivní, nikoliv pouze co je deklarováno na disku.

```text
configure-nat-gateway.sh     configure-firewall.sh
          |                            |
          +------------+---------------+
                       |
                       v
                ip addr / ip link
                       |
                       v
               aktuální runtime stav
```

### Rozdělení nftables konfigurace

Projekt odděluje routing/NAT od firewallu služeb běžících přímo na Raspberry Pi.

```text
configure-nat-gateway.sh
        |
        +--> IPv4 forwarding
        +--> FORWARD policy drop
        +--> LAN -> WAN forwarding
        +--> NAT / masquerade
        |
        v
/etc/nftables.d/rpi-gateway-nftables.conf


configure-firewall.sh
        |
        +--> INPUT policy drop
        +--> loopback
        +--> established,related
        +--> DHCP
        +--> DNS z LAN
        +--> SSH z LAN
        +--> ICMP z LAN
        |
        v
/etc/nftables.d/rpi-gateway-firewall.conf


                /etc/nftables.conf
                        |
             +----------+----------+
             |                     |
             v                     v
 rpi-gateway-nftables.conf   rpi-gateway-firewall.conf
```

`configure-nat-gateway.sh` tedy řeší provoz **přes** gateway, zatímco `configure-firewall.sh` řeší provoz směřující **na samotné Raspberry Pi**.

### Čas a DNSSEC

```text
WAN / Internet
      |
    Chrony
      |
      +--> correct system time
              |
              +--> rpi-gateway-bind-time-sync.service
                       |
                       +--> restart named.service
                                |
                                +--> DNSSEC validation with correct time
```

---

## Přehled skriptů

**Čtyři základní skripty** (`network`, `nat-gateway`, `kea-dhcp`, `bind`) společně vytvářejí IPv4 gateway s DHCP a interní DNS doménou. Pět dalších skriptů řeší správu, zabezpečení, doplňkové funkce a servis. Podpůrná klasifikace firewallu neznamená, že jej lze v produkčním provozu bezpečně vynechat.

| Skript | Skupina | Funkce |
|---|---|---|
| `configure-network.sh` | **Základní** | Persistentní `eth0`/`wlan0`, statická LAN IPv4, Wi-Fi WAN, interní DNS search domain a metadata priorit Wi-Fi sítí v Netplanu. |
| `configure-nat-gateway.sh` | **Základní** | IPv4 forwarding a nftables FORWARD/NAT mezi LAN a WAN. |
| `configure-kea-dhcp.sh` | **Základní** | Kea DHCPv4, rezervace, Kea D2 a společný TSIG secret pro BIND. |
| `configure-bind.sh` | **Základní** | BIND: interní forward/reverse zóny, rekurzivní DNS, TSIG, Chrony a DNSSEC. |
| `configure-administrator.sh` | Podpůrný | Účet `administrator`, sudo, volitelné ruční nastavení času a časové zóny, synchronizace času, APT, veřejné SSH klíče z GitHubu a konfigurace SSH. |
| `configure-wifi-priority.sh` | Podpůrný | Aplikuje priority Wi-Fi sítí nad standardní konfigurací Netplanu prostřednictvím `wpa_supplicant` a systemd. |
| `configure-firewall.sh` | Podpůrný (doporučený) | Ochrana hostitele pomocí nftables INPUT, přístup k SSH a DNS jen z LAN; FORWARD/NAT nemění. |
| `repair-packages.sh` | Servisní | Obnova stavu APT/dpkg při neúspěšných aktualizacích; na konci provede `apt upgrade`. |
| `configure-daily-reboot.sh` | Volitelný | Systemd timer pro každodenní restart o půlnoci; standardně není potřebný. |

Všechny aktuální instalační a servisní skripty vypisují po úspěšném dokončení závěrečnou tabulku `Parameter | Value` s výsledným nastavením či provedenými kroky. Hodnoty v tabulce se odvíjejí od skutečné konfigurace a stavu služby; nejde o důkaz funkčnosti všech služeb v síti.

---

## Doporučené pořadí instalace

| Pořadí | Krok | Kategorie | Poznámka |
|---:|---|---|---|
| 0 | `repair-packages.sh` | Servisní | Pouze při problémech s APT/dpkg; není povinným instalačním krokem. |
| 1 | `configure-administrator.sh` | Podpůrný | Účet, volitelné ruční nastavení času a časové zóny, APT a SSH v jednom skriptu. |
| 2 | `configure-network.sh` | **Základní** | LAN, WAN a interní DNS doména. |
| 3 | Restart Raspberry Pi | **Doporučený** | Uplatnění persistentních názvů síťových rozhraní a síťové konfigurace. |
| 4 | `configure-wifi-priority.sh` | Podpůrný | Volitelně při požadavku na priority více Wi-Fi sítí. |
| 5 | `configure-nat-gateway.sh` | **Základní** | IPv4 forwarding a NAT. |
| 6 | `configure-firewall.sh` | Podpůrný (doporučený) | Ochrana hostitele a omezení SSH na LAN. |
| 7 | `configure-kea-dhcp.sh` | **Základní** | DHCPv4, Kea D2 a příprava TSIG. |
| 8 | `configure-bind.sh` | **Základní** | Interní DNS, BIND a Chrony. |
| 9 | Ruční dokončení Kea–BIND | Dokončení | Zapnout DDNS a nastavit DHCP DNS server na LAN IP gateway. |
| 10 | Ověření funkčnosti | Kontrola | DHCP, NAT, firewall, SSH, interní A/PTR i externí DNS. |
| — | `configure-daily-reboot.sh` | Volitelný | Pouze při doložené provozní potřebě. |

Restart v bodě 3 je doporučený, nikoliv automaticky vynucený. **Před spuštěním NAT, firewallu a BINDu** však musí být aktivní cílové názvy rozhraní a statická LAN IPv4 adresa: tyto skripty kontrolují runtime stav sítě. Pokud se restart odloží, musí být cílové síťové nastavení již účinné jiným způsobem. `configure-wifi-priority.sh` navíc vyžaduje, aby Netplan již vygeneroval `/run/netplan/wpa-wlan0.conf`.

`configure-kea-dhcp.sh` musí předcházet `configure-bind.sh`, protože vytváří TSIG secret sdílený Kea D2 a BINDem. **Po instalaci BINDu ještě není integrace DHCP–DDNS automaticky zapnutá** a DHCP klienti zpočátku dostávají externí DNS server. Bod 9 je proto nezbytný pro dokončení plně funkční interní domény.

---

## Stažení a spuštění

### Stažení celého repozitáře

```bash
git clone https://github.com/vlastislavkrcmar/rpi-gateway.git
cd rpi-gateway
chmod +x *.sh
```

Jednotlivé skripty potom spouštějte s právy `root`:

```bash
sudo ./script-name.sh
```

### Stažení a spuštění jednoho skriptu

Pokud není potřeba klonovat celý repozitář, lze konkrétní skript stáhnout, nastavit mu právo ke spuštění a spustit jej v jednom příkazu. Změňte pouze hodnotu `SCRIPT`:

```bash
SCRIPT="configure-network.sh" && \
    curl -fL "https://raw.githubusercontent.com/vlastislavkrcmar/rpi-gateway/main/$SCRIPT" -o "$SCRIPT" && \
    chmod +x "$SCRIPT" && \
    sudo "./$SCRIPT"
```

Použití `&&` je záměrné: další krok se provede jen tehdy, pokud předchozí krok skončil úspěšně. Skript se nejprve uloží jako soubor a teprve potom spustí; projekt záměrně nepoužívá konstrukci typu `curl | sudo bash`.

> [!IMPORTANT]
> Skripty běží s právy `root`. Pro stabilní nasazení je bezpečnější použít zkontrolovaný Git commit nebo release místo měnící se větve `main`. Před spuštěním cizí nebo nově změněné verze zkontrolujte její obsah.

---

# repair-packages.sh

Servisní nástroj pro obnovu poškozeného stavu balíčkovacího systému, například po přerušené aktualizaci. **Není povinnou součástí každé instalace.**

```bash
sudo ./repair-packages.sh
```

Aktuální pořadí operací:

```bash
apt clean
rm -rf /var/lib/apt/lists/*
apt update
apt --fix-broken install
dpkg --configure -a
apt upgrade
```

Skript nepoužívá `-y`, takže APT může během oprav a aktualizací vyžadovat potvrzení. Čištění cache a seznamů balíčků vynucuje jejich opětovné stažení; před spuštěním je proto vhodné mít funkční internetové připojení. Poslední `apt upgrade` provede běžnou ruční aktualizaci balíčků nad rámec samotné opravy. Skript nemění nastavení automatických aktualizací a na konci vypíše přehled provedených kroků.

---

# configure-administrator.sh

Vytvoří a nastaví jednotné správcovské prostředí včetně SSH. **Samostatný `configure-ssh.sh` již není součástí aktuálního instalačního postupu.**

```bash
sudo ./configure-administrator.sh
```

Skript:

- používá účet `administrator`, vytvoří jej podle potřeby a přidá do skupiny `sudo`,
- standardně **zachová stávající systémové časové pásmo** (například `Etc/UTC`),
- při volbě ručního nastavení data a času nabídne současné pásmo jako výchozí a umožní zadat jiné platné IANA časové pásmo (například `Europe/Prague`),
- zapne síťovou synchronizaci času pomocí `timedatectl set-ntp true`,
- nabídne vypnutí automatických APT aktualizací pomocí `/etc/apt/apt.conf.d/99-rpi-disable-auto-updates` a vypnutí timerů `apt-daily.timer` a `apt-daily-upgrade.timer`,
- vyžádá GitHub username a stáhne veřejné SSH klíče z `https://github.com/<username>.keys`,
- zachová existující `authorized_keys`, pokud stažení neuspěje nebo není přijaté,
- nainstaluje úspěšně získané klíče do `/home/administrator/.ssh/authorized_keys` s oprávněním `0600`; adresář `.ssh` má oprávnění `0700`,
- **pouze po úspěšné instalaci klíčů** vytvoří projektový SSH drop-in, ověří syntaxi přes `sshd -t` a pokusí se znovu načíst aktivní `ssh.service`.

Projektový SSH drop-in:

```text
/etc/ssh/sshd_config.d/60-rpi-gateway.conf
```

Nastavuje:

```text
PubkeyAuthentication yes
PasswordAuthentication no
KbdInteractiveAuthentication no
PermitEmptyPasswords no
AuthenticationMethods publickey
```

Při neúspěchu stažení klíčů **vytvoření účtu pokračuje a SSH konfigurace zůstává beze změny**. Pokud `sshd -t` selže, skript obnoví předchozí projektový drop-in, případně odstraní nově vytvořený. Samotný `sshd -t` ověřuje syntaxi, nikoli účinné hodnoty direktiv v kombinaci s dalšími soubory; po instalaci lze použít `sshd -T` a ověřit skutečné přihlášení klíčem. Síťové omezení SSH na LAN zajišťuje až `configure-firewall.sh`.

Časové pásmo ovlivňuje zobrazení a interpretaci lokálního času, nikoli samotnou správnost synchronizovaného systémového času. Pro TLS a DNSSEC je rozhodující správný absolutní čas; používání `UTC` místo `Europe/Prague` samo o sobě nezpůsobuje problémy s certifikáty nebo časovou platností dat. Pokud ruční nastavení přeskočíte, skript časové pásmo nemění, pouze zapne síťovou synchronizaci.

Pro stažení klíčů z GitHubu je nutné funkční internetové připojení a použitelný systémový čas pro HTTPS. Veřejné klíče nejsou tajné; privátní klíče se nesmějí ukládat do repozitáře. Kontrola staženého souboru ve skriptu ověřuje rozpoznaný typ klíče na řádcích, **nikoli kryptografickou platnost samotných klíčů**.

Pokud jsou automatické APT aktualizace vypnuté, je nutné **bezpečnostní aktualizace pravidelně provádět ručně**. `repair-packages.sh` je opravný nástroj, nikoli náhrada pravidelné údržby.

---

# configure-network.sh

Nastaví persistentní názvy síťových rozhraní a vytvoří síťovou konfiguraci pomocí Netplanu.

```bash
sudo ./configure-network.sh
```

Aktuální výsledné názvy rozhraní jsou:

```text
eth0   LAN
wlan0  WAN / Wi-Fi
```

## Výběr fyzických rozhraní

Skript nejprve zobrazí:

```bash
ip -br link
```

Poté vyžádá MAC adresu fyzického LAN a WLAN rozhraní. MAC adresy validuje a normalizuje na lowercase.

Podle nich vytvoří:

```text
/etc/systemd/network/10-rpi-gateway-lan.link
/etc/systemd/network/11-rpi-gateway-wlan.link
```

## LAN

Skript vyžádá statickou IPv4 adresu bez prefixu. Projekt v současnosti používá `/24`.

Příklad:

```text
Static IPv4 address of eth0 (without /24): 192.168.3.250
```

Výsledná LAN konfigurace obsahuje:

- `dhcp4: false`,
- `dhcp6: false`,
- `accept-ra: false`,
- `link-local: []`,
- statickou IPv4 `/24`,
- lokální DNS adresu rovnou LAN IP gateway,
- interní DNS search domain.

Skript vyžádá interní search domain, například:

```text
int.example.com
```

a zapisuje ji do:

```yaml
nameservers:
  addresses:
    - 192.168.3.250
  search:
    - int.example.com
```

Tato hodnota je později autoritativním zdrojem pro Kea i BIND prostřednictvím `netplan get`.

## Wi-Fi / WAN

WAN používá DHCPv4. Skript umožňuje zadat jednu nebo více Wi-Fi sítí.

Pokud je dostupný příkaz `iw`, zobrazí nalezená SSID. Wi-Fi heslo:

- se zadává skrytě,
- zadává se dvakrát,
- musí mít 8 až 63 znaků.

Alespoň jedna Wi-Fi síť musí být nakonfigurována.

### Priority Wi-Fi sítí

Po zadání SSID se skript zeptá na jeho prioritu **ještě před zadáním hesla**. Platí:

- rozsah `100–950`, krok `50`, výchozí hodnota `100`,
- každé SSID i každá priorita se smí v konfiguraci vyskytovat pouze jednou,
- vyšší číslo znamená preferovanější Wi-Fi síť,
- k dispozici je nejvýše 18 různých priorit.

Příklad části vygenerovaného `/etc/netplan/60-rpi-gateway.yaml` (SSID jsou neutrální příklady a hesla jsou výhradně zástupné hodnoty, které se musí nahradit):

```yaml
access-points:
  "WiFi-Primary": # rpi-wpa-priority: 100
    auth:
      key-management: psk
      password: "REPLACE_WITH_WIFI_PASSWORD_1"
  "WiFi-Backup": # rpi-wpa-priority: 200
    auth:
      key-management: psk
      password: "REPLACE_WITH_WIFI_PASSWORD_2"
```

`rpi-wpa-priority` je **komentář a projektová metadata**, nikoliv parametr Netplanu. Samotné `netplan generate`, `netplan apply` ani restart bez nainstalované služby tyto priority do `wpa_supplicant` nepřenesou. O to se stará samostatný `configure-wifi-priority.sh`. Na konci síťový skript vypíše přehled SSID a priorit, nikoliv hesla.

Pro každé SSID generuje konfiguraci s explicitním PSK key managementem:

```yaml
auth:
  key-management: psk
  password: "..."
```

Toto je záměrné. Při testování Raspberry Pi 5 byl u smíšeného WPA2/WPA3 režimu pozorován nespolehlivý SAE/WPA3 association, zatímco WPA2/PSK byl stabilní. Komentář vysvětlující toto rozhodnutí je vložen přímo do generovaného Netplan YAML.

Na WAN se používá:

```yaml
dhcp4-overrides:
  use-domains: false
```

DNS servery získané z WAN DHCP tak zůstávají použitelné, ale search domain dodaná externím DHCP nepřepisuje interní návrh gateway.

## Netplan soubor a secrets

Výsledný soubor:

```text
/etc/netplan/60-rpi-gateway.yaml
```

obsahuje Wi-Fi hesla a je vytvářen s oprávněním:

```text
root:root 0600
```

Skript jeho obsah z bezpečnostních důvodů nevypisuje na terminál.

## Validace a aplikace

Před aplikací:

```bash
netplan generate
```

Poté se administrátora zeptá:

```text
Apply the new Netplan configuration now? [y/N]:
```

Výchozí odpověď je `No`.

> [!WARNING]
> `netplan apply` může přerušit aktivní SSH spojení nebo změnit IP adresu zařízení.

Kontrola po konfiguraci:

```bash
netplan get
ip -br addr
resolvectl status
wpa_cli -i wlan0 status
```

> [!CAUTION]
> Kompletní výstup `netplan get` může obsahovat Wi-Fi konfiguraci včetně přihlašovacích údajů. Před zveřejněním nebo sdílením výstup vždy zkontrolujte; pro běžnou diagnostiku preferujte cílené dotazy jako `netplan get ethernets.eth0.addresses` a `netplan get ethernets.eth0.nameservers.search`.

---

# configure-wifi-priority.sh

Nainstaluje podporu priorit Wi-Fi sítí definovaných v komentářích Netplanu. **Je samostatný vůči `configure-network.sh`:** síťový skript pouze připraví SSID, hesla a komentáře, zatímco tento instalační skript zajistí jejich uplatnění ve `wpa_supplicant`.

Spouštějte jej po `configure-network.sh` a po prvním restartu, kdy již existuje vygenerovaný soubor `/run/netplan/wpa-wlan0.conf`:

```bash
sudo ./configure-wifi-priority.sh
```

Instalační skript udržuje všechny potřebné části v **jednom zdrojovém `.sh` souboru**. Vytváří nebo při opakované instalaci přepisuje:

```text
/usr/local/sbin/rpi-wifi-priority.sh
/etc/systemd/system/rpi-wifi-priority.service
/etc/systemd/system/netplan-wpa-wlan0.service.d/10-rpi-wifi-priority.conf
```

Názvy rozhraní, zdrojového souboru Netplanu, runtime skriptu a systemd jednotek jsou uvedeny v proměnných na začátku instalátoru. Vygenerovaný runtime skript nevyžaduje žádné parametry.

## Princip nastavení priorit

Runtime skript:

1. Načte z `/etc/netplan/60-rpi-gateway.yaml` komentáře ve tvaru `# rpi-wpa-priority: 100` a ověří jejich hodnoty i jednoznačnost.
2. Pro jednotlivá SSID doplní nebo aktualizuje `priority=` v Netplanem generovaném `/run/netplan/wpa-wlan0.conf` (bez změny hesel). Soubor přepíše pouze tehdy, pokud se jeho obsah změnil.
3. Pokud již běží `wpa_supplicant` na `wlan0`, nastaví priority také pomocí `wpa_cli`; nevyvolává restart Wi-Fi ani přepnutí právě fungujícího spojení.

Soubor `/run/netplan/wpa-wlan0.conf` se při startu systému generuje znovu a manuálně zapsané priority v něm nejsou trvalé. Trvalé jsou **komentáře v Netplanu a systemd integrace**, která priority při každém startu Wi-Fi znovu aplikuje.

## Systemd a pořadí startu

`rpi-wifi-priority.service` je jednorázová služba (`Type=oneshot`). Drop-in pro Netplanem generovanou `netplan-wpa-wlan0.service` zajišťuje pořadí:

```text
netplan-configure.service
          |
          v
rpi-wifi-priority.service
          |
          v
netplan-wpa-wlan0.service
```

Používá `Wants=` a `After=`: chyba prioritní služby **nemá blokovat start Wi-Fi**. Samostatné `systemctl enable` ani timer nejsou potřeba. Při bootu je očekávané, že skript pouze upraví WPA konfigurační soubor, protože `wpa_supplicant` ještě neběží.

Instalátor provede kontrolu syntaxe vygenerovaného Bash skriptu a systemd jednotky, `systemctl daemon-reload` a nakonec rovnou:

```bash
systemctl start rpi-wifi-priority.service
```

Tím nastaví priority i na právě běžícím systému. **Neprovádí `netplan apply` a nerestartuje připojení.** Úspěšně dokončená `oneshot` služba má obvykle stav `inactive (dead)` a `status=0/SUCCESS`.

## Ruční změna a opakovaná instalace

Při změně **pouze priority** upravte příslušný komentář v `/etc/netplan/60-rpi-gateway.yaml` a spusťte:

```bash
sudo systemctl start rpi-wifi-priority.service
```

Pokud měníte SSID nebo heslo, je nejprve nutné promítnout síťovou konfiguraci pomocí `netplan apply` (nebo restartu) a teprve poté aktualizovat priority. `netplan apply` může přerušit SSH spojení. Samotná vyšší priorita rovněž nezaručuje okamžité přepnutí z již připojené Wi-Fi sítě.

Při změně **instalačního skriptu nebo systemd konfigurace** spusťte znovu:

```bash
sudo ./configure-wifi-priority.sh
```

Instalátor přepíše své tři soubory, znovu načte systemd konfiguraci a spustí prioritní službu. Zdrojový `configure-network.sh` se kvůli tomu měnit ani spouštět nemusí.

---

# configure-nat-gateway.sh

Nastaví Raspberry Pi jako IPv4 gateway mezi LAN a WAN pomocí nftables.

```bash
sudo ./configure-nat-gateway.sh
```

## Runtime síťový stav

Skript záměrně nepoužívá `netplan get` pro výpočet aktivních forwarding/NAT pravidel. LAN a WAN rozhraní administrátor vybere z aktuálně existujících rozhraní a LAN adresu skript čte z runtime stavu pomocí `ip`.

To chrání před situací, kdy je v Netplanu uložena nová adresa, ale zatím nebyla aplikována.

## IPv4 forwarding

Skript vytvoří:

```text
/etc/sysctl.d/60-rpi-gateway.conf
```

s:

```text
net.ipv4.ip_forward=1
```

## nftables forwarding a NAT

Vytváří:

```text
/etc/nftables.d/rpi-gateway-nftables.conf
```

Forward chain používá `policy drop` a:

- zahazuje `invalid`,
- povoluje `established,related`,
- povoluje LAN -> WAN,
- nepovoluje nové WAN -> LAN spojení,
- provádí IPv4 `masquerade` směrem do WAN.

Tento skript nevytváří INPUT firewall a neomezuje SSH. Ochranu služeb běžících přímo na Raspberry Pi zajišťuje samostatný `configure-firewall.sh`.

## Validace a aplikace

Před aplikací skript validuje vlastní modul i celý hlavní nftables soubor:

```bash
nft -c -f /etc/nftables.d/rpi-gateway-nftables.conf
nft -c -f /etc/nftables.conf
```

Před změnou vytváří timestampované zálohy existujících projektových souborů a `/etc/nftables.conf`. Aktivace je potvrzována administrátorem `[y/N]`.

---

# configure-firewall.sh

Nastaví host firewall pro provoz směřující přímo na Raspberry Pi.

```bash
sudo ./configure-firewall.sh
```

Skript vytváří:

```text
/etc/nftables.d/rpi-gateway-firewall.conf
```

a přidá jeho `include` do:

```text
/etc/nftables.conf
```

## INPUT policy

Firewall používá:

```text
INPUT default drop
```

Povoluje pouze provoz potřebný pro současnou IPv4 gateway architekturu:

```text
loopback                        all
established,related             all

WAN -> gateway:
DHCP server reply               UDP 67 -> 68

LAN -> gateway:
DHCP client request             UDP 68 -> 67
DNS                             UDP/53
DNS                             TCP/53
SSH                             TCP/22
ICMP                            IPv4
```

SSH je povoleno pouze přes zvolené LAN rozhraní a ze zjištěného LAN `/24` subnetu. DNS je z LAN povoleno na UDP i TCP portu 53. Kea D2 port `53001` není z LAN ani WAN povolen, protože D2 poslouchá pouze na `127.0.0.1`.

Ostatní nový INPUT provoz je zahozen. OUTPUT provoz tento firewall neomezuje. **Neomezuje ani provoz LAN → WAN:** ten řeší samostatný FORWARD/NAT modul. Nejsou zavedeny plošné limity počtu paketů; ochrana před zahlcením samotného WAN připojení tím není zaručena.

## Validace a aplikace

Před aplikací skript provede:

```bash
nft -c -f /etc/nftables.d/rpi-gateway-firewall.conf
nft -c -f /etc/nftables.conf
```

Aplikace je potvrzována administrátorem:

```text
Apply the new firewall configuration now? [y/N]:
```

> [!WARNING]
> Po aktivaci firewallu bude nové SSH spojení povoleno pouze z LAN. Pokud je aktuální administrativní spojení vedeno přes WAN nebo jinou nepovolenou cestu, může být při restartu nftables přerušeno.

---

# configure-kea-dhcp.sh

Nainstaluje a nakonfiguruje:

- `kea-dhcp4-server`,
- `kea-dhcp-ddns-server`,
- DHCPv4 subnet a pool,
- DHCP host reservations,
- Kea D2 listener na `127.0.0.1:53001`,
- forward a reverse DDNS domény,
- HMAC-SHA256 TSIG secret pro komunikaci Kea D2 -> BIND.

```bash
sudo ./configure-kea-dhcp.sh
```

## LAN IP a interní DNS doména

Kea už neparsuje konkrétní YAML soubor pomocí `awk` a nevyžaduje opakované ruční zadání domény.

Používá výslednou konfiguraci Netplanu:

```bash
netplan get ethernets.eth0.addresses
netplan get ethernets.eth0.nameservers.search
```

Z první statické IPv4 adresy získá gateway IP. Z první search domain získá interní DNS doménu.

Například:

```text
Netplan address:       192.168.3.250/24
Netplan search domain: int.example.com
```

vede na:

```text
HOST_IP       = 192.168.3.250
DOMAIN_SEARCH = int.example.com
DOMAIN_NAME   = int.example.com.
```

Tím Kea používá stejnou doménu, kterou definoval `configure-network.sh`.

## MAC gateway

MAC adresa LAN rozhraní se neuchovává jako produkční hodnota ve skriptu. Načítá se z aktuálního rozhraní:

```text
/sys/class/net/eth0/address
```

a validuje se před použitím.

## DHCP síť

Současný návrh předpokládá `/24`. Z gateway IP skript odvodí:

- LAN subnet,
- DHCP pool,
- reverse DNS zónu.

Výchozí DHCP rozsah je definován šablonově jako poslední oktety `101-199`.

## Rezervace

Rezervace jsou odděleny do:

```text
/etc/kea/kea-dhcp4-reservations.conf
```

Skript obsahuje záměrné šablonové rezervace, které má administrátor podle potřeby přepsat. Smyslem je zachovat přímo v souboru syntaxi pro rychlé přidávání pevných DHCP adres.

Hostname rezervace gateway skript přebírá z aktuálního systému pomocí `hostnamectl --static` (`HOST_NAME`). Stejný systémový hostname používá BIND pro DNS jméno gateway. Druhá rezervace s MAC `aa:bb:cc:dd:ee:ff` a adresou končící `.101` je pouze šablona; před produkčním použitím upravte její hodnoty podle konkrétního klienta nebo rezervaci odstraňte.

## DHCP options

Kea distribuuje:

- default gateway = LAN IP Raspberry Pi,
- DNS server = dočasně `8.8.8.8` před dokončením BIND konfigurace,
- `domain-name` = `DOMAIN_SEARCH` bez koncové tečky.

`domain-name` umožňuje klientům používat single-label hostname, například `sensor1`, který resolver doplní na `sensor1.int.example.com`.

## Kea DHCP-DDNS / D2

D2 přijímá Name Change Requests pouze na:

```text
127.0.0.1:53001/UDP
```

D2 používá JSON NCR a HMAC-SHA256 TSIG a je připraven posílat RFC 2136 změny do BINDu na `127.0.0.1:53`.

## TSIG secret

Kea používá:

```text
/etc/kea/kea-ddns-tsig.secret
```

Pokud soubor neexistuje nebo je prázdný, vytvoří nový 256bitový Base64 secret. Existující neprázdný secret se zachová.

> [!IMPORTANT]
> Po instalaci BINDu secret bezdůvodně neregenerujte. Kea D2 a BIND musí používat stejný TSIG secret.

## Zálohy a validace

Před přepsáním existujících Kea souborů skript vytváří timestampované zálohy. Chybějící soubory při první instalaci nejsou považovány za chybu. **Opakované spuštění ale přepíše `kea-dhcp4.conf` i `kea-dhcp4-reservations.conf` nově generovanými výchozími hodnotami.** Pokud již bylo ručně aktivováno DDNS a změněn DHCP DNS server na BIND, tyto změny se vrátí na `false` a `8.8.8.8`; je potřeba je znovu provést. TSIG secret se naproti tomu při existenci neprázdného souboru zachová.

Konfiguraci validuje pod skutečným účtem služby `_kea`:

```bash
runuser -u _kea -- /usr/sbin/kea-dhcp4 -t /etc/kea/kea-dhcp4.conf
runuser -u _kea -- /usr/sbin/kea-dhcp-ddns -t /etc/kea/kea-dhcp-ddns.conf
```

## DDNS je zpočátku vypnuto

Před instalací BINDu zůstává:

```json
"enable-updates": false,
"ddns-send-updates": false,
"ddns-override-client-update": false
```

Po instalaci BINDu aktivuje administrátor DDNS ručně.

---

# configure-bind.sh

Nainstaluje a nakonfiguruje:

- BIND,
- DNS nástroje,
- Chrony,
- interní forward DNS zónu,
- interní reverse DNS zónu,
- TSIG autentizaci pro Kea D2,
- dynamické zóny v `/var/lib/bind`,
- rekurzivní DNS pro LAN,
- DNSSEC validaci,
- pomocnou systemd službu pro restart BINDu po synchronizaci času.

```bash
sudo ./configure-bind.sh
```

## LAN IP a interní DNS doména přes Netplan

BIND používá stejný zdroj pravdy jako Kea:

```bash
netplan get ethernets.eth0.addresses
netplan get ethernets.eth0.nameservers.search
```

Skript tedy nemá interní DNS doménu konkrétní instalace zapsanou ve zdrojovém kódu a neparsuje `/etc/netplan/60-rpi-gateway.yaml` pomocí vlastního `awk` parseru.

Z `DOMAIN_SEARCH` vytvoří absolutní BIND zónu:

```text
int.example.com  ->  int.example.com.
```

Před změnou běžícího BINDu navíc ověří, že LAN IPv4 vrácená Netplanem je skutečně aktivní na `eth0`. Pokud je v Netplanu uložena nová, ale ještě neaplikovaná adresa, skript skončí a požádá administrátora o `netplan apply` nebo reboot.

## Závislost na Kea

Před spuštěním musí existovat:

```text
/etc/kea/kea-ddns-tsig.secret
```

BIND tento secret čte, ale nemění jej. Vytvoří z něj vlastní key declaration:

```text
/etc/bind/kea-ddns.key
```

## BIND listen adresy

BIND naslouchá pouze na:

```text
127.0.0.1:53
LAN_IP:53
```

IPv6 listener je vypnutý. WAN/WLAN rozhraní není přímo vystavené jako DNS listener.

## Rekurze

Rekurzivní dotazy jsou povoleny jen z:

- `localhost`,
- LAN `/24`.

Konfigurace používá:

```conf
forwarders {
    8.8.8.8;
};

forward first;
dnssec-validation auto;
```

## DNS hostname gateway

Hostname DNS serveru BIND získává přímo pomocí `hostnamectl --static` (`DNS_HOST_NAME`). Kea používá stejný zdroj pro hostname rezervace gateway, takže v běžném případě jsou názvy automaticky konzistentní. Případná změna systémového hostname již vytvořené dynamické DNS záznamy automaticky nepřejmenuje.

## Interní DNS zóny

Skript vytvoří:

```text
/etc/bind/rpi-gateway-zones.conf
```

a dynamické zone files v:

```text
/var/lib/bind/
```

Forward zóna při prvním vytvoření obsahuje A záznam DNS serveru. Reverse zóna obsahuje PTR záznam gateway.

Existující neprázdné dynamické zóny se při opakovaném spuštění nepřepisují, protože mohou obsahovat dynamické záznamy a `.jnl` journal.

## DDNS update-policy

Kea D2 může pomocí TSIG aktualizovat pouze potřebné typy záznamů:

Forward zóna:

```text
A
DHCID
```

Reverse zóna:

```text
PTR
DHCID
```

## DNSSEC a synchronizace času

Správný systémový čas je pro DNSSEC zásadní. Raspberry Pi může po úplném odpojení napájení nastartovat s chybným časem a BIND může začít DNSSEC validovat dříve, než Chrony čas opraví.

Projekt proto vytváří:

```text
/etc/systemd/system/rpi-gateway-bind-time-sync.service
```

Služba nezablokuje start BINDu. Samostatně čeká na:

```bash
chronyc -h 127.0.0.1,::1 waitsync 0 0.1 0.0 1
```

a po úspěšné synchronizaci jednou provede:

```bash
systemctl restart named.service
```

Interní autoritativní DNS tak může běžet i bez WAN/NTP, zatímco po získání správného času se BIND restartuje a DNSSEC validace začne s korektními hodinami. Skript BINDu spouští také testovací `dig` dotazy, ale jejich prázdný výstup sám o sobě nemusí instalaci zastavit; skutečné DNS odpovědi proto ověřte v závěrečné kontrole.

---

# Aktivace Kea DHCP-DDNS po instalaci BINDu

`configure-bind.sh` záměrně automaticky nepřepisuje `kea-dhcp4.conf`.

Po ověření BINDu administrátor upraví:

```text
/etc/kea/kea-dhcp4.conf
```

Změnit:

```json
"enable-updates": false
```

na:

```json
"enable-updates": true
```

Změnit:

```json
"ddns-send-updates": false
```

na:

```json
"ddns-send-updates": true
```

Změnit:

```json
"ddns-override-client-update": false
```

na:

```json
"ddns-override-client-update": true
```

`ddns-override-client-update` je důležité například pro Windows klienty. V této architektuře má forward i reverse změnu provádět Kea přes D2 a BIND.

Současně změňte DHCP option `domain-name-servers` z externího resolveru `8.8.8.8` na LAN IP BIND serveru. Teprve tím začnou klienti využívat interní DNS zónu; pro převzetí nové DHCP option mohou potřebovat obnovit DHCP lease.

Poté:

```bash
runuser -u _kea -- \
    /usr/sbin/kea-dhcp4 \
    -t /etc/kea/kea-dhcp4.conf
```

A po úspěšné validaci:

```bash
systemctl restart kea-dhcp4-server.service
```

---

# configure-daily-reboot.sh

Vytvoří:

```text
/etc/systemd/system/daily-reboot.service
/etc/systemd/system/daily-reboot.timer
```

Timer používá:

```text
OnCalendar=*-*-* 00:00:00
AccuracySec=1s
Persistent=false
```

**Denní restart není standardně doporučený.** Kea ukládá DHCP zápůjčky perzistentně a BIND spravuje DNS cache bez nutnosti restartu celého systému. Tento skript má smysl pouze při konkrétním provozním problému. Jeho spuštění timer skutečně povolí a aktivuje.

Před aktivací:

```bash
systemd-analyze verify \
    /etc/systemd/system/daily-reboot.service \
    /etc/systemd/system/daily-reboot.timer
```

Poté:

```bash
systemctl daemon-reload
systemctl enable --now daily-reboot.timer
```

Po aktivaci skript vypíše závěrečnou tabulku se stavem timeru a termínem příštího restartu. Chcete-li plánovaný restart zrušit, použijte:

```bash
sudo systemctl disable --now daily-reboot.timer
```

---

# Vytvářené a upravované soubory

## Administrátor a SSH

```text
/home/administrator/.ssh/authorized_keys
/etc/ssh/sshd_config.d/60-rpi-gateway.conf   # jen po úspěšné instalaci GitHub klíčů
/etc/apt/apt.conf.d/99-rpi-disable-auto-updates  # volitelně
```

## Network

```text
/etc/systemd/network/10-rpi-gateway-lan.link
/etc/systemd/network/11-rpi-gateway-wlan.link
/etc/netplan/60-rpi-gateway.yaml
```

## Wi-Fi priority

```text
/usr/local/sbin/rpi-wifi-priority.sh
/run/netplan/wpa-wlan0.conf   # generuje Netplan, upravuje runtime skript
```

## Gateway / nftables

```text
/etc/sysctl.d/60-rpi-gateway.conf
/etc/nftables.conf
/etc/nftables.d/rpi-gateway-nftables.conf
/etc/nftables.d/rpi-gateway-firewall.conf
```

## Kea

```text
/etc/kea/kea-dhcp4.conf
/etc/kea/kea-dhcp-ddns.conf
/etc/kea/kea-dhcp4-reservations.conf
/etc/kea/kea-ddns-tsig.secret
```

## BIND

```text
/etc/bind/named.conf.options
/etc/bind/named.conf.local
/etc/bind/rpi-gateway-zones.conf
/etc/bind/kea-ddns.key
/var/lib/bind/db.<forward-zone>
/var/lib/bind/db.<reverse-zone>
```

Dynamické zóny mohou mít také `*.jnl`.

## systemd

```text
/etc/systemd/system/rpi-wifi-priority.service
/etc/systemd/system/netplan-wpa-wlan0.service.d/10-rpi-wifi-priority.conf
/etc/systemd/system/rpi-gateway-bind-time-sync.service
/etc/systemd/system/daily-reboot.service
/etc/systemd/system/daily-reboot.timer
```

---

# Bezpečnost

Do veřejného GitHub repozitáře nikdy neukládejte:

- privátní SSH klíče,
- produkční Wi-Fi hesla,
- API tokeny,
- GitHub tokeny,
- `/etc/kea/kea-ddns-tsig.secret`,
- `/etc/bind/kea-ddns.key`,
- jiné secrets.

Veřejné SSH klíče mohou být veřejně dostupné.

Důležité body:

- Netplan soubor obsahující Wi-Fi hesla má `root:root 0600` a instalační skript jeho obsah nevypisuje.
- TSIG secret se generuje lokálně a nesmí být commitnut do repozitáře.
- `configure-administrator.sh` stahuje pouze veřejné SSH klíče z administrátorem zadaného GitHub účtu.
- Netplan slučuje všechny aktivní `*.yaml` soubory v `/etc/netplan/`.
- Kea a BIND používají `netplan get`, nikoliv textové parsování jednoho YAML souboru.
- `configure-nat-gateway.sh` mění forwarding/NAT konfiguraci až po validaci a potvrzení administrátora.
- `configure-firewall.sh` používá pro INPUT výchozí `policy drop` a aplikaci provádí až po validaci a potvrzení administrátora.
- SSH je z firewallu dostupné pouze z LAN subnetu přes LAN rozhraní. Ověření SSH autentizace a síťové omezení přístupu jsou dvě nezávislé vrstvy.
- DNS je z LAN povoleno na UDP/TCP 53.
- DHCP server je dostupný přes LAN a DHCP odpovědi pro WAN klienta jsou povoleny přes WAN.
- Kea D2 zůstává dostupné pouze přes loopback.
- OUTPUT provoz z Raspberry Pi není v současné architektuře omezen. Projekt neomezuje množství provozu vycházejícího z LAN; nepřidává plošné rate limity. Nevyžádaná nová spojení WAN → LAN blokuje NAT/FORWARD a nová spojení WAN → host blokuje INPUT firewall. To samo nezaručuje ochranu před zahlcením WAN linky.
- dynamické BIND zóny mohou používat `.jnl`; ruční editace aktivních dynamických zón není doporučena.
- Vypnutí automatických aktualizací vyžaduje pravidelnou ruční instalaci bezpečnostních oprav.
- skripty stahované z GitHubu a spouštěné jako `root` jsou privilegovaný kód; pro stabilní instalaci preferujte konkrétní commit nebo release.

---

# Zkušenosti z ladění a přijatá řešení

Projekt nevznikl pouze jako návrh: při jeho vývoji vzniklo **funkční Raspberry Pi 5 včetně BINDu**. Následující přehled zachycuje konkrétní problémy z provozu a ladění i úpravy, které z nich vyplynuly. U každého případu rozlišuje pozorovanou závadu, opravu chyby v kódu a záměrnou prevenci; **nejde o tvrzení, že každá popsaná závada nastala při každé instalaci**.

| Případ | Povaha poznatku | Zjištění a použité řešení |
|---|---|---|
| Přerušené aktualizace APT/dpkg | Provozní zkušenost | Po neúspěšných aktualizacích bylo potřeba dokončit opravu balíčků. `repair-packages.sh` obnovuje APT metadata, provádí `apt --fix-broken install` před `dpkg --configure -a` a poté `apt upgrade`. `configure-administrator.sh` dovoluje vypnout automatické aktualizace; bezpečnostní aktualizace je pak nutné dělat ručně. |
| Poškozený APT `MergeList` při ruční aktualizaci | Potvrzená provozní událost; příčina neznámá | `apt update` ohlásil `Encountered a section with no Package: header` nad lokálním indexem `resolute-security/multiverse/binary-arm64`. Pomohlo pouze `apt clean`, odstranění `/var/lib/apt/lists/*` a nové `apt update`. Není potvrzena souvislost s vypnutím automatických aktualizací, NAT ani poruchou SD karty. Další šetření až při případném opakování. |
| Kea nemůže otevřít konfiguraci | Pozorovaná chyba při testování | Přímá validace `kea-dhcp4` jako `root` narazila na omezení AppArmor a oprávnění souborů. Skript nastavuje čitelnost pro služební účet `_kea` a kontroluje konfiguraci příkazem `runuser -u _kea -- /usr/sbin/kea-dhcp4 -t /etc/kea/kea-dhcp4.conf`. |
| Nespolehlivé spojení Wi-Fi ve smíšeném WPA2/WPA3 režimu | Pozorované chování při testování | Při použití SAE/WPA3 byly pozorovány problémy s asociací. Generovaný Netplan proto pro tuto konfiguraci explicitně používá `auth.key-management: psk` (WPA2/PSK). Toto rozhodnutí není tvrzením o nefunkčnosti WPA3 obecně. |
| Externí DNS přes BIND vrací `SERVFAIL` | Pozorovaná chyba při ladění | BIND může nastartovat se špatným časem před synchronizací Chrony, což naruší DNSSEC validaci. Pomáhá porovnání `dig` s přepínačem `+cd`, kontrola `chronyc tracking` a restart `named.service` po synchronizaci. Projekt proto instaluje `rpi-gateway-bind-time-sync.service`. |
| Načítání Wi-Fi priorit v Bashi | Opravená chyba zdrojového kódu | Zachycení `BASH_REMATCH` se nyní provádí bezprostředně po úspěšném, nenegovaném `[[ ... =~ ... ]]`. Tím se předchází použití neplatných zachycených skupin. |
| Netplan nemá projektové priority SSID | Návrhové rozhodnutí | Priority se ukládají jako komentáře `rpi-wpa-priority` v YAML. Samostatná služba je přenáší do generovaného `wpa_supplicant` souboru a podle možností také do běžící služby. Samotný Netplan tyto komentáře nezpracovává. |
| Rozdíl mezi konfigurací na disku a aktivní sítí | Preventivní opatření | Kea a BIND získávají LAN adresu a doménu přes `netplan get`; NAT a firewall odvozují pravidla z aktivní IP přes `ip`. BIND navíc vyžaduje, aby jeho cílová LAN adresa už byla skutečně aktivní. |
| Zprovoznění DHCP–DNS | Záměrný instalační krok, nikoli automatická oprava | Kea začíná s vypnutými DDNS aktualizacemi a DHCP DNS serverem `8.8.8.8`. Až po konfiguraci BINDu se ručně zapínají tři DDNS volby a DHCP DNS se mění na LAN IP gateway. Opakované spuštění Kea tyto úpravy přepíše. |

### Provozní incident: poškozený lokální index APT (listopad 2026)

Při **ručním `apt update`** se objevilo hlášení `Encountered a section with no Package: header` a `Problem with MergeList` pro soubor `/var/lib/apt/lists/archive.ubuntu.com_ubuntu_dists_resolute-security_multiverse_binary-arm64_Packages`. Následující postup problém **prokazatelně odstranil**:

```bash
sudo apt clean
sudo rm -rf /var/lib/apt/lists/*
sudo apt update
```

Tato oprava obnovila metadata repozitářů; **nevyžadovala** spuštění celého `repair-packages.sh`, opravy závislostí ani změnu konfigurace automatických aktualizací. **Příčina poškození souboru nebyla zjištěna.** Chyba sama o sobě nedokazuje opotřebení SD karty, výpadek napájení ani souvislost s NAT; uvedené možnosti nebyly potvrzeny.

Po následném ručním `apt upgrade` byl jednorázovým restartem aktivován kernel `7.0.0-1024-raspi`. Při kontrole po restartu byla dostupná RAM přibližně **508 MiB z 894 MiB**, bez swapu, a tabulka conntrack obsahovala **45 z 7 168** možných spojení (přibližně 0,63 %). Krátké měření `vmstat` nevykazovalo soustavnou vysokou diskovou zátěž ani čekání CPU na I/O. Systém používá **16GB SD kartu** (`mmcblk0`, 14,5 GiB); poskytnuté startovní výpisy kernelu neobsahovaly zjevné I/O nebo EXT4 chyby. Tyto výsledky popisují **stav po restartu**, neprokazují příčinu dřívějšího poškození APT indexu a nevylučují přechodné závady.

**Rozhodnutí:** Dokud se chyba nezopakuje, neprovádět další zásahy; volitelný `configure-daily-reboot.sh` zůstává **neaplikovaný**. Denní restart není řešením neobjasněné integrity indexů APT ani preventivním „čištěním“ RAM. Pokud se problém vrátí, nejprve zachovat chybový výstup a ověřit volné místo, kernelové I/O zprávy, stav SD karty a napájení; teprve poté opakovat opravu indexů.

### Provozní incident: poškozený balíček při upgradu (prosinec 2026)

Při aktualizaci na SD kartě se objevila chyba `dpkg-deb` během rozbalování balíčku `libctf-nobfd0`:

```text
zstd error: Data corruption detected
dpkg-deb: error: <decompress> subprocess failed with exit status 2
Error: Sub-process /usr/bin/dpkg returned an error code (1)
```

Souhrn APT uváděl také selhání `libdbus-1-3` a `distro-info-data`. Kontrola `dpkg --audit` následně ukázala větší počet rozbalených, ale dosud nenakonfigurovaných balíčků. **Integrita dat při dekompresi selhala, ale příčina poškození není prokázána**: samotný výpis nerozlišuje chybu lokálního `.deb` archivu od závady úložiště či jiné chyby při zpracování dat.

Na další **čisté instalaci, před spuštěním `configure-administrator.sh`**, ruční `apt upgrade` čekal na zámek `/var/lib/dpkg/lock-frontend`, který držel proces `unattended-upgrades`. Šlo o očekávanou ochranu před souběžnou správou balíčků, nikoli samo o sobě o chybu. Pozdější `apt upgrade` již vykazoval `Upgrading: 0, Installing: 0, Removing: 0, Not Upgrading: 0`. Tento souhrn potvrzuje, že nebyly nabízeny další aktualizace, **nikoli automaticky dokončenou konfiguraci všech balíčků**; tu ověřuje `dpkg --audit`.

Pro opravu neúplné instalace použijte po skončení všech ostatních APT/dpkg procesů:

```bash
sudo dpkg --configure -a
sudo apt --fix-broken install
sudo dpkg --audit
```

Při podezření na vadný lokálně stažený `.deb` archiv lze před opravou smazat cache balíčků a aktualizovat seznamy (soubory se při potřebě stáhnou znovu):

```bash
sudo apt clean
sudo apt update
sudo apt --fix-broken install
sudo dpkg --configure -a
sudo dpkg --audit
```

Pokud APT navrhne odstranění důležitých systémových balíčků, návrh bez prověření nepotvrzujte. Neodstraňujte zámkové soubory APT/dpkg a nepřerušujte probíhající instalaci násilně. Pro zjištění původní chyby zachovejte výstup a použijte `sudo tail -n 160 /var/log/apt/term.log`.

Během diagnostiky byla zjištěna teplota procesoru přibližně **50 °C** a `vcgencmd get_throttled` vrátilo **`throttled=0x0`**. Firmware tedy v okamžiku kontroly nehlásil aktivní ani zachycené příznaky tepelného throttlingu či podpětí; toto měření však neprokazuje, že se žádná přechodná závada nemohla objevit jindy. Při dalším problému má smysl sledovat teplotu právě v průběhu aktualizace. Automatické aktualizace lze při prvotní konfiguraci vypnout pomocí `configure-administrator.sh`; bezpečnostní opravy je pak nutné provádět ručně.

### Jak ověřovat problém, nikoliv jen úspěšné ukončení skriptu

- **Kea:** ověřte konfiguraci pod účtem `_kea`, stav služby a případné AppArmor `DENIED` události v journalu.
- **Wi-Fi:** kontrolujte zvlášť vygenerovaný `/run/netplan/wpa-wlan0.conf` a skutečně použitý režim připojení přes `wpa_cli -i wlan0 status`. U priorit zkontrolujte hodnoty `priority=`.
- **BIND / DNSSEC:** při `SERVFAIL` porovnejte standardní `dig @127.0.0.1 example.com A` s dotazem obsahujícím `+cd`, pak ověřte Chrony a log `named.service`.
- **DHCP–DNS:** samotný běh BINDu nepotvrzuje aktivované DDNS. Na klientovi ověřte DHCP DNS server, A/PTR záznamy a případně aktualizaci po přidělení nové DHCP adresy.

Podrobné příkazy jsou v kapitole **Diagnostika**. Při sdílení výstupů zkontrolujte výskyt hesel, skutečných SSID, MAC adres a interních údajů.

> [!NOTE]
> Aktuální Raspberry Pi podle provozního potvrzení funguje včetně BINDu; z devíti skriptů nebyl použit pouze volitelný denní restart. Během vývoje se ale skripty opakovaně měnily. Tento provozní výsledek **není náhradou za kompletní test čisté instalace z posledních verzí zveřejňovaných souborů**. Stav ručního DDNS propojení je nutné ověřit zvlášť.

---

# Diagnostika

> [!CAUTION]
> Kompletní `netplan get` může zobrazit citlivou Wi-Fi konfiguraci. Výstup nesdílejte bez kontroly a anonymizace.

## APT / dpkg a oprava aktualizací

```bash
sudo dpkg --audit
sudo tail -n 160 /var/log/apt/term.log
```

Neúplně nakonfigurované balíčky lze po ukončení dalších APT procesů opravit postupem:

```bash
sudo dpkg --configure -a
sudo apt --fix-broken install
sudo dpkg --audit
```

Pokud je podezření na poškozené stažené balíčky, nejprve obnovte lokální cache a metadata:

```bash
sudo apt clean
sudo apt update
sudo apt --fix-broken install
sudo dpkg --configure -a
sudo dpkg --audit
```

`apt upgrade` s nulovým počtem aktualizací ještě nezaručuje prázdný výstup `dpkg --audit`. Zámek držený procesem `unattended-upgrades` znamená, že je nutné počkat na dokončení jiné správy balíčků; zámkové soubory nemažte.

## Teplota Raspberry Pi a omezení výkonu

```bash
vcgencmd measure_temp
watch -n 2 vcgencmd measure_temp
vcgencmd get_throttled
```

`watch` průběžně obnovuje teplotu každé dvě sekundy; ukončení je možné pomocí `Ctrl+C`. Příklad výsledku kontroly:

```text
throttled=0x0
```

`0x0` značí, že firmware v době kontroly nehlásí aktuální ani zaznamenané příznaky throttlingu či podpětí. Naměřených přibližně **50 °C** při testování nebylo známkou přehřívání; opakovaná měření během zátěže jsou průkaznější než jediný odečet po ní. Na systémech bez `vcgencmd` lze často použít `/sys/class/thermal/thermal_zone0/temp` (hodnota v tisícinách °C).

## Síť a Netplan

```bash
ip -br link
ip -br addr
ip route
netplan generate
netplan get
netplan get ethernets.eth0.addresses
netplan get ethernets.eth0.nameservers.search
resolvectl status
```

## Wi-Fi

```bash
iw dev wlan0 link
wpa_cli -i wlan0 status
wpa_cli -i wlan0 list_networks
sudo grep -E '^[[:space:]]*(ssid=|priority=)' /run/netplan/wpa-wlan0.conf
systemctl status rpi-wifi-priority.service --no-pager
journalctl -b -u rpi-wifi-priority.service -u netplan-wpa-wlan0.service --no-pager
```

Při běžném startu systému se prioritní služba úspěšně dokončí **před** spuštěním `netplan-wpa-wlan0.service`. Její stav `inactive (dead)` po dokončení není chyba; kontrolujte `status=0/SUCCESS` a hodnoty `priority=`.

## IPv4 forwarding a nftables

```bash
sysctl net.ipv4.ip_forward
nft -c -f /etc/nftables.conf
nft list ruleset
nft list table inet rpi_gateway_filter
nft list table ip rpi_gateway_nat
nft list table inet rpi_gateway_firewall
systemctl is-enabled nftables
systemctl is-active nftables
```

## Kea DHCPv4

```bash
systemctl status kea-dhcp4-server.service --no-pager
runuser -u _kea -- \
    /usr/sbin/kea-dhcp4 \
    -t /etc/kea/kea-dhcp4.conf
journalctl -b -u kea-dhcp4-server.service --no-pager
```

## Kea D2

```bash
systemctl status kea-dhcp-ddns-server.service --no-pager
runuser -u _kea -- \
    /usr/sbin/kea-dhcp-ddns \
    -t /etc/kea/kea-dhcp-ddns.conf
ss -lunp | grep 53001
```

## BIND

```bash
systemctl status named.service --no-pager
named-checkconf
dig @127.0.0.1 example.com A +time=10 +tries=1
```

Interní zónu a reverse dotazy přizpůsobte hodnotám vráceným:

```bash
netplan get ethernets.eth0.nameservers.search
netplan get ethernets.eth0.addresses
```

## Chrony a DNSSEC

```bash
chronyc tracking
chronyc sources -v
systemctl status rpi-gateway-bind-time-sync.service --no-pager
journalctl -b -u rpi-gateway-bind-time-sync.service --no-pager
```

Pokud běžný externí DNS dotaz vrací `SERVFAIL`, ale varianta s `+cd` funguje, zkontrolujte systémový čas a log BINDu:

```bash
dig @127.0.0.1 example.com A +cd +time=10 +tries=1
journalctl -b -u named.service --no-pager
```

---

# Kontrola před commitem a nasazením

Bash syntaxe:

```bash
bash -n repair-packages.sh
bash -n configure-administrator.sh
bash -n configure-network.sh
bash -n configure-wifi-priority.sh
bash -n configure-nat-gateway.sh
bash -n configure-firewall.sh
bash -n configure-kea-dhcp.sh
bash -n configure-bind.sh
bash -n configure-daily-reboot.sh
```

Netplan:

```bash
netplan generate
```

Kea DHCPv4:

```bash
runuser -u _kea -- /usr/sbin/kea-dhcp4 -t /etc/kea/kea-dhcp4.conf
```

Kea D2:

```bash
runuser -u _kea -- /usr/sbin/kea-dhcp-ddns -t /etc/kea/kea-dhcp-ddns.conf
```

BIND:

```bash
named-checkconf
```

nftables:

```bash
nft -c -f /etc/nftables.d/rpi-gateway-nftables.conf
nft -c -f /etc/nftables.d/rpi-gateway-firewall.conf
nft -c -f /etc/nftables.conf
```

systemd:

```bash
systemd-analyze verify /etc/systemd/system/rpi-wifi-priority.service
systemd-analyze verify /etc/systemd/system/rpi-gateway-bind-time-sync.service
systemd-analyze verify \
    /etc/systemd/system/daily-reboot.service \
    /etc/systemd/system/daily-reboot.timer
```

SSH:

```bash
sshd -t
sshd -T | grep -E '^(pubkeyauthentication|passwordauthentication|kbdinteractiveauthentication|authenticationmethods) '
```

---

# Známá současná omezení

- LAN návrh předpokládá IPv4 `/24`.
- `configure-network.sh` používá výsledné názvy `eth0` a `wlan0`.
- Kea i BIND při více LAN adresách/search domains používají první odpovídající hodnotu vrácenou Netplanem.
- `HOST_NAME` v Kea a `DNS_HOST_NAME` v BINDu přebírají hodnotu z `hostnamectl --static`.
- `configure-kea-dhcp.sh` obsahuje šablonové DHCP rezervace určené k úpravě před produkčním provozem.
- Opakované spuštění Kea přepíše jeho konfigurační soubor a rezervace, včetně ruční aktivace DDNS a přepnutí DNS serveru na BIND.
- Kea → D2 → BIND DDNS se po instalaci BINDu zapíná ručně; klienti do té doby dostávají externí DNS `8.8.8.8`.
- host firewall používá INPUT `policy drop` a povoluje pouze služby potřebné pro současnou IPv4 gateway architekturu,
- OUTPUT provoz z Raspberry Pi není omezen,
- IPv6 LAN služby projekt v současnosti neposkytuje.
- Wi-Fi WAN je závislá na externím AP a DHCP.
- Prioritní komentáře mají vlastní projektový formát; runtime skript čte konkrétní `/etc/netplan/60-rpi-gateway.yaml`, nikoliv sloučený výstup `netplan get`.
- Vyšší priorita určuje preferenci při výběru sítě, ale sama nevynucuje okamžité přepnutí existujícího Wi-Fi spojení.
- synchronizace času pro DNSSEC je závislá na dostupnosti WAN/NTP; interní BIND však není čekáním na synchronizaci blokován.
- Denní restart není nutný k běžné údržbě DHCP databáze nebo DNS cache; `configure-daily-reboot.sh` zůstává volitelný.
- Pokud jsou automatické APT aktualizace vypnuty, bezpečnostní opravy se instalují ručně.

---

# Doporučená kontrola po kompletní instalaci

```bash
ip -br addr
netplan get ethernets.eth0.addresses
netplan get ethernets.eth0.nameservers.search
sudo grep -E '^[[:space:]]*(ssid=|priority=)' /run/netplan/wpa-wlan0.conf

sysctl net.ipv4.ip_forward

systemctl is-active nftables
systemctl is-active kea-dhcp4-server.service
systemctl is-active kea-dhcp-ddns-server.service
systemctl is-active named.service

chronyc tracking

nft list ruleset
nft list table inet rpi_gateway_firewall
```

Na DHCP klientovi ověřte:

- získání IPv4 adresy z požadovaného poolu,
- gateway nastavenou na LAN IP Raspberry Pi,
- po dokončení BIND konfigurace DNS server nastavený na LAN IP Raspberry Pi,
- search domain odpovídající interní Netplan doméně,
- překlad interních A záznamů,
- překlad interních PTR záznamů,
- překlad externích DNS jmen,
- přístup do Internetu přes NAT.

Pokud je aktivní DDNS, ověřte také, že nový DHCP lease vytvoří odpovídající forward i reverse DNS záznam.
