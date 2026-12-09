# MacSync-Lite v0.1.1 — Build 2

Aggiornamento della prima versione pubblica per il collaudo operativo.

- Trasferimenti SMB esclusivamente tramite Rclone diretto; nessuna cartella tecnica Lite sul server e nessun fallback nativo.
- Conservazione delle cartelle tecniche preesistenti. Pulizia mirata dei soli temporanei locali identificati con certezza.
- Capacità rilevata durante la scansione destinazione e stima persistente nello snapshot; riserva minima del 15% sullo spazio stimato, considerando anche la nuova copia prima della sostituzione. Nessuna interrogazione supplementare di capacità durante la sincronizzazione.
- Diagnostica Rclone classificata e velocità effettiva durante il trasferimento, dalle statistiche già disponibili.
- Recupero mirato delle operazioni interrotte: verifica del percorso interessato, confronto integrale dei contenuti quando necessario e ripianificazione delle operazioni non pubblicate. Nessuna scansione completa automatica per il recupero; se l'esito non è dimostrabile, la sincronizzazione si blocca.

## Dopo l'aggiornamento

Eseguire una scansione destinazione prima di nuove copie per inizializzare la stima di capacità. Il database precedente viene migrato automaticamente; configurazione, snapshot e sistema di aggiornamento restano indipendenti dal MacSync originale. Gli aggiornamenti Sparkle mantengono lo stesso identificativo e la stessa chiave pubblica. Il backup preventivo è locale.

La riserva del 15% è una stima, non una garanzia contro scritture esterne. In caso di arresto anomalo con un processo di trasferimento non confermato come terminato, può essere necessario riavviare il Mac. Le destinazioni devono essere dedicate alla sincronizzazione; il mirroring non sostituisce un backup.

macOS 13 o successivo, Intel e Apple Silicon. App firmata ad hoc, non notarizzata. Prima dell'uso operativo con dati reali, effettuare un collaudo su cartelle dedicate con mirroring disabilitato.
