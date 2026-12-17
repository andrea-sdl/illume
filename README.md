# Lume

CLI Swift per macOS 14+, Xcode 16. Nessun pacchetto esterno. Prototipo da compilare e validare su Mac.

## Primo montaggio
Esegui swift test e swift build -c release. Metti input.mov (SDR con audio, almeno 12 s) accanto ai JSON. Lancia:

    .build/release/lume sdr.json demo.mov
    .build/release/lume audio.json traccia.m4a
    .build/release/lume copy.json tagli.mov
    bash bench.sh sdr.json 1.0

Gli esempi uniscono [0,5) e [7,12). Ripeti un file per spezzarlo oppure cambia file per ogni clip. Tempi in secondi. Ometti start/end per usare inizio/fine. I percorsi di input sono relativi al progetto. Il file di destinazione deve essere nuovo.

## Stili
styles.json definisce rettangoli in frazioni del fotogramma, origine in basso a sinistra. size è relativa all'altezza. Usa nomi PostScript. Il testo si riduce per entrare nel rettangolo. La sfumatura va dal colore pieno in basso al trasparente in alto. I livelli seguono l'ordine del JSON e il tempo del montaggio finale. fade in secondi agisce su entrata e uscita. Per aggiungere un logo inserisci {"style":"logo","file":"mark.png","start":1,"end":4} in layers. Per cambiare font a una sola scritta aggiungi font al livello. Per un look SDR aggiungi "lut":"look.cube" al progetto. Solo LUT 3D RGB lineari sRGB, dominio 0–1, rosso più veloce, prima dei titoli. Le LUT log o Rec.709 gamma richiedono una conversione.

## Limiti da verificare
AVMutableComposition monta la prima traccia video e il primo audio. Usa sorgenti omogenee per geometria, orientamento, codec, cadenza e colore. copy dipende dai fotogrammi chiave. audio esporta M4A. sdr ricodifica in Rec.709. fps intero opzionale. Rendering con Core Image su Metal, testi e immagini preparati una volta. AVAssetExportSession sceglie l'encoder, senza garanzia hardware.
hlg.json e pq.json richiedono rispettivamente HLG e PQ BT.2020 e usano HEVC. Sperimentali. Il controllo della funzione di trasferimento in uscita non prova profondità 10 bit o fedeltà delle alte luci. Verificare su mire HDR, waveform e monitor HDR prima di lavori finali. Niente tone mapping tra HDR e SDR, Dolby Vision dinamico o mix di formati. Verificare anche la rotazione dei video verticali.

## Prestazioni
bash bench.sh audio.json 4 m4a oppure bash bench.sh copy.json 5. La soglia è un esempio. 1x significa tempo reale. Un riscaldamento e cinque export, mediana minima obbligatoria. time riporta anche CPU e memoria. Per misurare regressioni conserva lo stesso filmato, stili, alimentazione e macchina, usa il 90% della mediana iniziale come soglia. Confronta FFmpeg a parità di qualità, dimensione, fps e contenuti. Per le ventole misura anche Energy Impact e pressione termica su export lunghi. Nessun risultato misurato incluso.
