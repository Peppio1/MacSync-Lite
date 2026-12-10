# MacSync-Lite v0.1.3 — Build 4

## Correzioni operative

- Riconoscimento dei percorsi univoci equivalenti per maiuscole/minuscole e rappresentazione Unicode, conservando il nome effettivo sulla sorgente e sulla destinazione. Nessuna rimozione degli accenti o rinomina remota superflua. Le collisioni distinte sulla sorgente ricevono suffissi numerici quando risolvibili.
- Le cancellazioni indipendenti possono proseguire dopo errori circoscritti di copia. I possibili spostamenti non completati restano protetti mediante metadati locali; in presenza di inventari mancanti o dipendenze incerte la protezione può ancora rimandare le cancellazioni.
- Dati sorgenti aggiornati con l'inventario già effettuato durante la sincronizzazione, senza una scansione aggiuntiva. Se l'inventario è incompleto, viene conservato il precedente totale completo.
- Esportazione CSV e TXT con riepiloghi e dettagli disponibili dei singoli eventi: percorsi, messaggi, esito, dimensioni e nomi rettificati. Le informazioni provengono dal registro locale; controllare i dati privati prima di condividere il log.
- Avvio al login: verifica dello stato effettivo di SMAppService, pulsante di riparazione della registrazione e monitoraggio SMB/risveglio indipendente dalla finestra aperta. Installare l'app in Applicazioni e verificare le autorizzazioni in Elementi login. Il riavvio e il login effettivi sul Mac dell'utente richiedono un collaudo operativo.

## Protezioni mantenute

Snapshot incrementale, riserva stimata del 15% rilevata durante la scansione destinazione, Rclone diretto su SMB, nessuna nuova cartella tecnica Lite sul server e nessuna scansione completa della destinazione durante la sincronizzazione ordinaria. Il mirroring non sostituisce un backup.

macOS 13 o successivo, Intel e Apple Silicon. App firmata ad hoc, non notarizzata. Aggiornamento Sparkle con chiave e identificativo invariati. Configurazione e snapshot restano indipendenti da MacSync originale.
