# MacSync-Lite

Variante indipendente di MacSync per macOS 13+, Intel e Apple Silicon. **In sviluppo: non utilizzare su archivi reali prima del collaudo.**

Mirroring unidirezionale: verifica completa locale + SMB manuale o programmata, snapshot SQLite della destinazione; ogni sincronizzazione scansiona solo la sorgente, rettifica i nomi incompatibili localmente, calcola il delta e aggiorna lo snapshot per le operazioni riuscite. Nessun FSEvents, coda eventi o riconciliazione storica. Installazione e stato separati dal MacSync originale.

Provenienza dei componenti recuperati: Peppio1/MacSync-Public, commit fb867dc6f723e93e8a9e88c654f306e6f05c274e. Il repository originale è usato esclusivamente in lettura.

Non eseguire contemporaneamente i due motori sugli stessi percorsi (neppure con alias/mount differenti). La destinazione deve essere dedicata al mirror; modifiche esterne sono rilevabili soltanto in verifica completa o durante controlli mirati. Nessuna pubblicazione automatica; i test GitHub vengono avviati esplicitamente.
