# MacSync-Lite v0.1.2 — Build 3

Aggiornamento operativo della versione 0.1.1.

## Novità

- Scansioni delle sorgenti e delle destinazioni configurate, indipendentemente dalle coppie vuote o incomplete. Solo le coppie complete possono essere sincronizzate; occorre una scansione iniziale valida per una nuova coppia.
- Rettifica automatica dei nomi sulla sorgente prima dei trasferimenti. I nomi validi già occupati vengono preservati; le rettifiche in collisione ricevono il primo suffisso numerico libero, ad esempio `foto(1).jpg`. Le collisioni non risolvibili in sicurezza vengono segnalate.
- Mirroring e rettifica attivi per impostazione iniziale. La migrazione dalla versione precedente li abilita una volta; le modifiche successive delle preferenze vengono conservate. Le protezioni contro cancellazioni massive o sorgenti vuote sono configurabili.
- La sorgente è autorevole per l'eliminazione dei percorsi già inventariati: una modifica o sostituzione sul server non costituisce più, da sola, motivo di blocco della cancellazione. Restano i controlli sulla radice corretta, sulla reale assenza dalla sorgente e sulla non ambiguità dei percorsi. Le directory sono eliminate senza ricorsione.
- Errori circoscritti di copia o cancellazione vengono registrati; le operazioni indipendenti e le altre coppie disponibili possono proseguire. Gli esiti incerti rimangono isolati nel database e sono verificati nei cicli successivi.
- Pulsante **Azzera dati** in Impostazioni: ripristina i dati interni di MacSync-Lite, previa conferma e riapertura, senza cancellare i file sincronizzati o le credenziali.

## Protezioni mantenute

La sincronizzazione ordinaria usa la scansione locale delle sorgenti e lo snapshot persistente; non esegue scansioni complete della destinazione. Gli elementi aggiunti sul server e non inventariati sono rilevati alla successiva scansione destinazione. Le copie di tutte le coppie precedono le cancellazioni, che vengono rimandate se esistono copie non confermate, per evitare perdite durante gli spostamenti tra sorgenti.

La capacità resta una stima rilevata durante la scansione destinazione, con riserva minima del 15%. Nessuna cartella tecnica Lite viene creata sulle destinazioni SMB. In presenza di identità ambigue, problemi di accesso, percorsi incompatibili non riparabili o arresti anomali non riconciliabili, può essere necessario un intervento esplicito.

## Aggiornamento

Configurazione e snapshot locali restano indipendenti da MacSync originale. Il database viene migrato automaticamente. Controllare le preferenze di mirroring e rettifica dopo l'aggiornamento. È consigliata una nuova scansione destinazione per aggiornare l'inventario e lo spazio stimato, soprattutto dopo errori o modifiche esterne.

macOS 13 o successivo, Intel e Apple Silicon. App firmata ad hoc, non notarizzata; aggiornamenti Sparkle firmati con la stessa chiave delle versioni precedenti. Il mirroring non sostituisce un backup. Collaudare su cartelle dedicate prima dell'uso su dati reali.
