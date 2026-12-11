# MacSync-Lite v0.1.5 — Build 6 (candidata, non ancora pubblicabile)

- Trasferimenti Rclone raggruppati per file nuovi, fino a 32 file / 128 MiB per lotto, con journal durevole, verifica degli esiti e recupero dei trasferimenti interrotti. Le copie di aggiornamento continuano individualmente. Nessuna sostituzione di Rclone con copie native.
- Destinazioni locali: trasferimento in area privata e pubblicazione esclusiva, con pulizia delle sole directory vuote verificate. Gli elementi temporanei non verificabili sono conservati.
- Coordinamento automatico delle pianificazioni nello stesso giorno (opzione attiva di default): scansione destinazione, quindi normale sincronizzazione con scansione delle sorgenti prima dei trasferimenti. Nessun secondo avvio automatico all'orario originale. Errore o annullamento della scansione sospende il ciclo concatenato.
- Il codice precedente all'attivazione definitiva ha superato test locali, SMB, migrazioni da v0.1.3 e v0.1.4 e packaging. Ultimo benchmark integrato su fixture di 24 file da 64 KiB: 13,91x in locale e 2,59x su SMB loopback rispetto al percorso individuale. Non sono misure sulla VPN o sui dati dell'utente.
- La candidata abilita esplicitamente il raggruppamento nell'app. Questa esatta revisione richiede nuovi collaudi, verifica UI, validazione su main e autorizzazione esplicita prima della pubblicazione.
