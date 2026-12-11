# MacSync-Lite v0.1.5 — Build 6

Pubblicata l'11 dicembre 2026 alle 12:44 CET. [Release e download](https://github.com/Peppio1/MacSync-Lite/releases/tag/v0.1.5).

- Nuovi file trasferiti con Rclone in lotti fino a 32 file / 128 MiB, journal durevole, verifica degli esiti e recupero mirato. Aggiornamenti di file esistenti individuali. Nessun fallback di copia nativa.
- Destinazioni locali: trasferimento in area privata e pubblicazione esclusiva; pulizia delle sole directory vuote verificate. Elementi non verificabili preservati.
- Coordinamento pianificazioni nello stesso giorno, attivo di default: scansione destinazione, quindi sincronizzazione ordinaria con scansione sorgenti prima dei trasferimenti. Nessun secondo avvio automatico all'orario originale. Errore o annullamento della scansione sospende il ciclo concatenato.
- Validazione esatta su main: [48773292081](https://github.com/Peppio1/MacSync-Lite/actions/runs/48773292081), 45 test locali effettivi (24 esclusi nel job locale), suite SMB 39/39, rimontaggio 1/1 e upgrade da v0.1.3 e v0.1.4. Packaging Universal, Sparkle e rifiuto alterazioni superati. [UI nativa](https://github.com/Peppio1/MacSync-Lite/actions/runs/48773292138) riuscita; sei PNG prodotti, non ispezionati visivamente in chat.
- Benchmark finale su fixture 24×64 KiB: 8,208/0,577 s (14,22×) locale; 10,977/4,157 s (2,64×) SMB loopback. Non sono misure sulla VPN o sui dati reali.
- [Firma e pubblicazione](https://github.com/Peppio1/MacSync-Lite/actions/runs/48775655022) concluse: sette asset verificati e feed pubblico confermato. Commit validato `6d7b1f6c6aa9cd3c7840d5c2647324a083c7f5ce`, tag su `c7898c09e3b455654e20aa22c73ec3b3fbd12d12`.

Rimane il collaudo sull'iMac effettivo, SMB Windows via VPN, login/riavvio e riconnessione con credenziali reali. Firma app ad hoc, non notarizzata; aggiornamenti Sparkle firmati separatamente.
