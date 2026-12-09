# wsm-build

Selbst gebaute Setup.exe für [WSM (Windows Subsystem for macOS)](https://github.com/mxhm11cr/WSM), aus dem Quellcode, auf GitHub Actions. Nachvollziehbar statt einer fremden .exe: Jeder Bau nennt die Commits, aus denen er entstand, und trägt eine signierte Herkunftsangabe (Build Provenance) von GitHub.

## Was gebaut wird

| Teil | Quelle | Commit |
|---|---|---|
| WSM (wsm.exe, wsmd.exe, WsmManager.exe, wsmlaunch.exe, Oberfläche, Installer-Skript) | mxhm11cr/WSM (v0.2.6) | `92e4b99a743180aa0626fb4958c50ef61bf4d278` |
| reims-ctl, reims-util, GPU-Bibliothek | steelbrain/reims-vgpu | `3731afd9b13416a24f74ec27a90b3913aef2dcc0` |
| QEMU mit reims-vgpu-Grafikgerät | steelbrain/qemu-reims-vgpu | `4571bc5fecb039e8cfd6837e077810fbe074e11b` |
| metal2vulkan | steelbrain/metal2vulkan | `0b0ac58eb0f69ed3b37007fbdf3b135a46f90699` |

Darauf kommen genau die Patches, die WSM selbst mitliefert (`packaging/patches`, Reihenfolge laut `QEMU-SOURCES.txt`): WHPX-Korrekturen für Windows 10/11 und AMD, schnellere VNC-Bildrate, 1-ms-Tastatur, der VK_INCOMPLETE-Fix in metal2vulkan und TCG für Windows auf arm64.

**Eigene Änderungen:**
1. Die Update-Prüfung von WSM fragt die Releases dieses Repos statt der offiziellen ab. So bietet WSM nie an, diesen Bau durch die offizielle (fremde) Setup.exe zu ersetzen. Automatisch installiert wird ohnehin nur, wenn man es in WSM einschaltet.
2. *Nur auf dem Branch `claude/wsmd-local-only`:* [`patches/wsmd-local-only.patch`](patches/wsmd-local-only.patch). wsmd, WSMs Hintergrunddienst, beantwortet seine Schnittstelle auf `127.0.0.1:17421` sonst ohne Anmeldung und erlaubt sie ausdrücklich jeder Webseite (`Access-Control-Allow-Origin: *`): Eine geöffnete Webseite könnte die macOS-VM löschen, starten oder stoppen, das Setup-Bild lesen oder Tasten ins Setup schicken. Mit dem Patch antwortet wsmd nur noch WSMs eigenem Fenster (`http://127.0.0.1:17421`) und WSMs Programmen; Anfragen mit fremder `Origin` oder fremdem `Host` (DNS-Rebinding) bekommen 403. Die Setup.exe heißt dann `WSM-Setup-0.2.6-selfbuilt-localonly-<sha>.exe`, und `build-info.txt` nennt den Patch.
3. *Ebenfalls nur auf `claude/wsmd-local-only`:* [`patches/wsm-temp-in-root.patch`](patches/wsm-temp-in-root.patch). Das laufend neu geschriebene Bild der App-Fenster (`wsm_stream_frame.ppm`) und heruntergeladene Updates landen in WSMs eigenem Ordner (`cache\tmp`, `cache\updates`) statt in `%TEMP%` auf C:.

**Alles in einem Ordner:** WSM nimmt den Ordner, in den es installiert wurde, als Speicherort, wenn daneben `ui\` liegt – also immer bei einer Installation. Wer im Setup z. B. `I:\WSM` wählt, hat dort die macOS-VM, den macOS-Installer, Caches, Logs und den WebView2-Cache. Auf C: bleiben dann nur Startmenü-/Desktop-Verknüpfungen und der Uninstall-Eintrag; `%LOCALAPPDATA%\WSM\root.txt` entsteht nur, wenn man in WSM einen *anderen* Speicherort wählt.

**Nicht gebaut** (geht nur auf einem Mac, liegt im reims-vgpu-Repo als Datei): die macOS-Kexts und das GPU-Option-ROM, die nur *in* der macOS-VM laufen. macOS selbst lädt WSM beim Einrichten direkt von Apple.

Ablauf: [`.github/workflows/build.yml`](.github/workflows/build.yml). Ergebnis: Artefakt `WSM-Setup-selfbuilt` mit `WSM-Setup-0.2.6-selfbuilt-<sha>.exe`, `SHA256SUMS.txt` und `build-info.txt`.

## Vor dem ersten Start: Checkliste

1. **Prüfskript laufen lassen** (ändert nichts, braucht keine Adminrechte):
   ```powershell
   pwsh -ExecutionPolicy Bypass -File .\tools\Check-WsmReady.ps1
   ```
   Es schreibt `wsm-check-report.txt` neben sich. Alles mit `FAIL` muss vorher behoben werden.
2. **BIOS: SVM Mode an** (AMD; bei Intel „Intel Virtualization Technology“). Das Skript liest es über Windows aus.
3. **Windows-Hypervisor-Plattform** einschalten (Windows-Features oder Admin-PowerShell: `Enable-WindowsOptionalFeature -Online -FeatureName HypervisorPlatform`), danach neu starten.
4. **Platz:** mindestens 120 GB frei auf einer SSD für macOS, Xcode und den iOS-Simulator. Den Speicherort in WSM *vor* dem Einrichten wählen (z. B. `E:\WSM`), sonst landet alles unter `%LOCALAPPDATA%\WSM` auf C:.
5. **Smart App Control:** Ist es an, blockiert Windows die unsignierte selbst gebaute Setup.exe. Vor dem Ausschalten bedenken: Ältere Windows-Versionen lassen es danach nur per Neuinstallation wieder einschalten; neuere erlauben das Zurückschalten in der Windows-Sicherheit. Steht es auf „Evaluierung“ oder „aus“, ist nichts zu tun.
6. **Grafiktreiber aktuell** (Vulkan 1.3) und **WebView2 Runtime** vorhanden (bei Windows 11 dabei).
7. **AMD-CPU:** WSM unterstützt AMD erst seit 0.2.6. Der erste Start kann lange schwarz bleiben – nicht abbrechen.
8. **Nach dem Einrichten:** In WSM RAM und Kerne für macOS vergeben (bei 48 GB: 12–16 GB, 6–8 Kerne). Für Xcode eine kostenlose Apple-ID.

## Den Bau prüfen

```powershell
# Prüfsumme der heruntergeladenen Datei mit SHA256SUMS.txt vergleichen
Get-FileHash .\WSM-Setup-0.2.6-selfbuilt-*.exe -Algorithm SHA256

# Herkunft prüfen: von diesem Repo, aus diesem Workflow gebaut (GitHub CLI)
gh attestation verify .\WSM-Setup-0.2.6-selfbuilt-*.exe --repo TripleKiller666/wsm-build
```

Der Installer installiert nur für den eigenen Benutzer (`%LOCALAPPDATA%\Programs\WSM`), ohne Adminrechte, ohne Dienste und ohne Änderungen an Firewall oder Defender.

## Lizenzen

WSM steht unter Apache-2.0, reims-vgpu und metal2vulkan unter ihren eigenen Lizenzen, QEMU unter GPL-2.0. Der Installer enthält alle Lizenztexte und die QEMU-Patches (`licenses\`). Dieses Repo enthält nur die Bauanleitung und das Prüfskript.
