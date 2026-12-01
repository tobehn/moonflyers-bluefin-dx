# moonflyers-bluefin-dx

Personal Bluefin-DX Custom-Image für [moonflyer](https://github.com/tobehn) — meinen **Schenker Vision M23** (Tongfang PH6PG01 / NB02, baugleich zum [TUXEDO InfinityBook Pro 16 Gen8](https://www.tuxedocomputers.com/en/TUXEDO-InfinityBook-Pro-16-Gen8.tuxedo)).

**Base:** [`ghcr.io/ublue-os/bluefin-dx-nvidia-open:stable`](https://github.com/ublue-os/bluefin)
**Registry:** `ghcr.io/tobehn/moonflyers-bluefin-dx:latest` — jeder Build bekommt zusätzlich die festen Tags `latest.JJJJMMTT` und `JJJJMMTT` (siehe [Rollback](#how-to-rebase)).
**Builds:** GitHub Actions daily (23:50 UTC) + on push

## Included customizations

| Feature | Purpose |
|---|---|
| **nvidia-open kernel driver** | dGPU (RTX 4060 Mobile) permanent am Host für PRIME Render Offload (FreeCAD, Blender, CUDA). Kein VM-Passthrough mehr. |
| **dGPU-Stromsparen (D3cold)** | Die dGPU schläft im Leerlauf (`NVreg_DynamicPowerManagement=0x02`, `nvidia-d3cold-pm.service`, `nvidia-persistenced` und `supergfxd` maskiert). EGL und Vulkan sind systemweit auf die iGPU gepinnt (`/usr/lib/environment.d/98-dgpu-igpu-pinning.conf`), und mutter ignoriert die NVIDIA-Karte per udev-Regel (`61-mutter-ignore-dgpu.rules`). Die Regel ist seit Fedora 45 nötig: mutter 51.1 stürzt sonst mit dem Pinning im Anmeldebildschirm ab. Kosten: Ausgänge an der dGPU sind unter GNOME tot; eDP, HDMI und Thunderbolt hängen an der iGPU. PRIME-Offload (`switcherooctl launch -g 1 <app>`) funktioniert weiter. |
| **tuxedo-drivers** (upstream + Schenker-DMI-Patch) | Tuxedo Control Center volle Features: Fan Curves, Battery Care, TGP-Toggle, Keyboard-Backlight. Siehe [Patches](#patches). |
| **Looking Glass client B7** + kvmfr module | Infrastruktur für VM-Framebuffer-Passthrough (aktuell ungenutzt, vorgehalten falls Windows-CAD nötig wird). |
| **fixtuxedo.service** | `/opt`-Symlink-Workaround für TCC auf OSTree. |
| **LogiOps** (`logid.service`) | Erweiterte Logitech-MX-Master-Konfiguration, Gesten. |
| **spacenavd** | 3D-Maus-Support (SpaceMouse). |
| **rpiboot** (from source) | Raspberry Pi USB Boot Tool. |
| **Claude Desktop** (`claude-desktop-unofficial`) | Offizielle Anthropic-Linux-App (Chat, Cowork, Code), als RPM umgepackt von [aaddrick/claude-desktop-debian](https://github.com/aaddrick/claude-desktop-debian). Nicht byte-identisch mit Anthropics Paket: `app.asar` ist gepatcht, dazu kommt ein eigener Launcher, der unter Wayland standardmäßig ohne Chromium-Sandbox startet (abschaltbar mit `CLAUDE_FORCE_SANDBOX=1`). Updates kommen mit jedem Image-Build. Diagnose: `claude-desktop-unofficial --doctor`. |
| **Utilities** | tmux, screen. |
| **Starship-Prompt-Default** | Voller Pfad im Prompt statt nur Repo-Ordnername (`/usr/share/moonflyers/starship.toml`). Greift nur ohne eigene `~/.config/starship.toml`. |

## How to rebase

Auf einem bestehenden Bluefin-System:

```bash
rpm-ostree rebase ostree-unverified-registry:ghcr.io/tobehn/moonflyers-bluefin-dx:latest
systemctl reboot
```

Für Updates reicht später:

```bash
rpm-ostree upgrade
systemctl reboot
```

Rollback bei Problemen:

```bash
rpm-ostree rollback
systemctl reboot
```

Das hält nur bis zum nächsten automatischen Update: `uupd` stellt täglich wieder `:latest` als Standard bereit. Ist `:latest` selbst kaputt, auf einen festen Stand wechseln (Datums-Tags bewegen sich nicht mehr):

```bash
sudo bootc switch ghcr.io/tobehn/moonflyers-bluefin-dx:latest.JJJJMMTT
systemctl reboot
```

Zurück auf den laufenden Stand: `sudo bootc switch ghcr.io/tobehn/moonflyers-bluefin-dx:latest`. Solange ein Datums-Tag gesetzt ist, kommen keine System-Updates. Kein Deployment dauerhaft pinnen (`ostree admin pin`): `/boot` (974 MB) fasst nur zwei Kernel-Sätze plus das nächste Update.

## Patches

Custom patches gegen Upstream-Sources liegen in [`build_files/patches/`](build_files/patches/) und werden in `build.sh` per `git apply` nach dem `git clone` angewendet.

| Patch | Betrifft | Grund |
|---|---|---|
| `0001-allow-schenker-dmi.patch` | `tuxedo-drivers` | Schenker Vision M23 ist hardware-identisch zum TUXEDO InfinityBook Pro 16 Gen8 (beide Tongfang PH6PG01/NB02), nur der DMI-Vendor unterscheidet sich. Upstream gatekeept Modul-Load auf `DMI_SYS_VENDOR = "TUXEDO"`, der CPU-Fallback greift auf Raptor Lake (13th Gen) nicht mehr. Patch forcet `tuxedo_is_compatible()` auf `return true`. |
| `gnif/PureSpice@8177f993` (upstream, kein File) | Looking Glass B7 → PureSpice-Submodul | Fedora 45 bringt nettle 4.0 mit, `sha1_digest()` hat dort keinen Längenparameter mehr. Wird nur angewendet, wenn der gepinnte Submodul-Stand `USE_NETTLE_GE_4` noch nicht enthält. Entfällt mit dem nächsten Looking-Glass-Release. |

## Secure Boot

**Aktiv.** Die selbst-gebauten Tuxedo-Module werden im Build mit einem eigenen MOK signiert (`CN=moonflyers-bluefin-dx module signing`): Private-Key als GitHub-Secret, per `--mount=type=secret,id=mok-key` in den Build-Step gereicht; das Public-Cert liegt im Image unter `/etc/pki/moonflyers-MOK.der`.

Einmaliges Enrollment auf neuer Hardware (danach Reboot, MOK-Manager bestätigen):

```bash
sudo mokutil --import /etc/pki/moonflyers-MOK.der
```

Prüfen: `mokutil --sb-state` → `SecureBoot enabled`, `modinfo -F signer tuxedo_io` → `moonflyers-bluefin-dx module signing`.

## Image signing (cosign)

Das Image selbst wird per cosign signiert (`cosign.pub` im Repo-Root, `SIGNING_SECRET` als GitHub-Secret). Verifikation durch User:

```bash
cosign verify --key cosign.pub ghcr.io/tobehn/moonflyers-bluefin-dx:latest
```

## Related

- [Machine-Notiz moonflyer](../../topics/administration/machines/moonflyer.md) (ai-vault) — Setup-Status, Hardware-Details, Akku-Management, TODOs
- [Upstream tuxedo-drivers](https://github.com/tuxedocomputers/tuxedo-drivers)
- [ublue-os/bluefin](https://github.com/ublue-os/bluefin) — Base-Image
- [TUXEDO InfinityBook Pro 16 Gen8](https://www.tuxedocomputers.com/en/TUXEDO-InfinityBook-Pro-16-Gen8.tuxedo) — baugleiche Referenz-Hardware

## Credits

Based on the [`ublue-os/image-template`](https://github.com/ublue-os/image-template) — huge thanks to the Universal Blue community for the bootc/OSTree infrastructure.
