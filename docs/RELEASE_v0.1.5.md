# MacSync-Lite v0.1.5 — Build 6 (sviluppo, non pubblicabile)

- Primo componente sperimentale di trasferimento Rclone a lotti per file nuovi: elenco letterale limitato a 32 file / 128 MiB, nessun overwrite o delete, protezione dei nomi e riuso del controllo cancellazione e diagnostica esistente.
- Il motore MirrorEngine non utilizza ancora i lotti. Integrazione subordinata a journal durevole per ogni file, riconciliazione verificata degli esiti e gestione sicura degli errori parziali, capacità, identità, collisioni, interruzione e ripresa.
- I test del trasporto isolato e i test di regressione devono superare il CI. Non dichiarare incrementi di prestazioni end-to-end prima della misura del motore integrato.
