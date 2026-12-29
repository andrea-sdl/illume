# Illume

Illume è un editor video per macOS da usare nel terminale o con un agente AI
tramite MCP. È scritto in Swift, senza pacchetti esterni, e disegna i fotogrammi
con Core Image su Metal. Questa guida riassume le funzioni principali. I dettagli
di ogni campo sono nella [guida alle ricette](docs/recipes.md) e nella
[guida alla revisione](docs/review.md), in inglese.

## Installazione

Con Homebrew servono Apple Silicon e macOS 26 o successivo. Xcode non serve.
Controlla `Formula/illume.rb` prima di autorizzarla. Se la tua versione di
Homebrew non ha `brew trust`, salta quel passaggio.

```sh
brew tap andrea-sdl/illume https://github.com/andrea-sdl/illume.git
brew trust --formula andrea-sdl/illume/illume
brew install andrea-sdl/illume/illume
illume --version
```

Per compilare dai sorgenti usa Xcode 26 o successivo ed esegui
`swift build -c release`. Il risultato funziona da macOS 14. Negli esempi che
seguono, `.build/release/illume` è il programma compilato. Se hai usato Homebrew
scrivi solo `illume`, `illume-focus` o `illume-stabilize`.

## Guida per gli agenti

`illume guide` stampa una breve introduzione e l'elenco degli argomenti, in
inglese. `illume guide clips` stampa un solo argomento. Per insegnare a Claude
Code a usare Illume, installa la skill e ripeti il comando dopo ogni aggiornamento:

```sh
mkdir -p ~/.claude/skills/illume
illume guide skill > ~/.claude/skills/illume/SKILL.md
```

## Primo montaggio
Prima di scegliere i tagli esegui `illume probe input.mov`. Stampa in JSON la durata
in secondi, le dimensioni dopo la rotazione e se c'è una traccia audio, che può
anche essere muta.

Dalla cartella dei sorgenti esegui swift test e swift build -c release. Metti input.mov (SDR con audio, almeno 12 s) accanto ai JSON. Lancia:

    .build/release/illume sdr.json demo.mov
    .build/release/illume audio.json traccia.m4a
    .build/release/illume copy.json tagli.mov
    bash bench.sh sdr.json 1.0

Gli esempi uniscono [0,5) e [7,12). Ripeti un file per spezzarlo oppure cambia file per ogni clip. Tempi in secondi. Ometti start/end per usare inizio/fine. I percorsi di input sono relativi al progetto. Il file di destinazione deve essere nuovo.

Illume rifiuta i campi che non conosce, nelle ricette e negli stili, e suggerisce
il nome più simile. In modalità `sdr` puoi esportare `.mov` o `.mp4`. In entrambi
i casi il video è H.264, adatto a qualsiasi browser, tranne quando cambia solo
l'audio di un file HEVC: in quel caso il video resta HEVC.

## Introduzioni senza girato

In modalità `sdr`, con `layout`, una clip può essere anche uno sfondo o
un'immagine. In entrambi i casi indica `duration`.

```json
{
  "mode": "sdr",
  "layout": "landscape",
  "fps": 30,
  "background": "101418",
  "clips": [
    {"duration": 3},
    {"file": "schermata.png", "duration": 3, "fit": "contain"},
    {"file": "registrazione.mov", "end": 10, "speed": 2, "hold": 1, "fit": "contain",
     "zooms": [{"time": 1, "left": 0.6, "top": 0.1, "width": 0.35, "height": 0.35}, {"time": 4}]},
    {"duration": 3}
  ],
  "styles": "stili-intro.json",
  "layers": [
    {"style": "titolo", "text": "Ecco l'app", "end": 3, "fadeOut": 0.3},
    {"style": "titolo", "text": "Provala oggi", "start": 12, "fade": 0.3, "fadeOut": 0}
  ],
  "audioTracks": [
    {"file": "voce.wav", "start": 3, "voice": true},
    {"file": "musica.wav", "audio": {"volume": 0.5, "fadeOut": 1,
      "ducking": {"thresholdDB": -42, "floor": 0.2, "attack": 0.1, "hold": 0.3, "release": 0.4}}}
  ]
}
```

Salva gli stili in `stili-intro.json`:

```json
{
  "titolo": {"kind": "text", "x": 0.1, "y": 0.44, "width": 0.8, "height": 0.12,
             "size": 0.09, "centered": true}
}
```

- `background` è il colore dietro le clip che non riempiono il fotogramma.
  `fit` vale `cover` (riempie e ritaglia) oppure `contain` (mostra tutto).
- `speed` va da 0,1 a 10 e conserva l'intonazione dell'audio. `hold` tiene fermo
  l'ultimo fotogramma, in silenzio. Funzionano anche nei livelli video.
- `zooms` avvicina a una zona dell'immagine. `left` e `top` partono dall'alto a
  sinistra, al contrario degli stili. Senza coordinate si
  torna all'inquadratura iniziale.
  I tempi contano dall'inizio della clip, dopo `speed`.
- `audioTracks` aggiunge musica, voce fuori campo ed effetti. I suoni con
  `ducking` si abbassano sotto la traccia principale e sotto quelli con
  `"voice": true`.
- Se il video si apre su uno sfondo o un'immagine, Illume codifica in due
  passaggi. Il primo fotogramma ha i colori giusti, ma l'esportazione richiede
  circa il doppio del tempo.
- Se per almeno 20 secondi non si muove nulla, per esempio una copertina sotto un
  podcast, Illume ne codifica pochi secondi e li ripete, quando così risparmia
  almeno metà del montaggio.
- Se l'audio di una clip dura più del video, l'ultima immagine resta sullo schermo.

## Controlli prima di esportare

```sh
illume check intro.json
illume sheet intro.json > provini.jpg
illume loudness intro.json
```

- `check` trova errori nella ricetta e testi che si sovrappongono, si riducono
  troppo, escono dal fotogramma o restano visibili per poco tempo. Avvisa anche
  quando una dissolvenza nasconde un testo sul primo fotogramma.
- `sheet` crea una sola immagine con i due lati di ogni taglio, ogni clip, ogni
  livello e la fine di ogni zoom.
- `loudness` misura volume (LUFS) e picco reale di una ricetta o di un filmato.
  Non legge le immagini della ricetta: per quelle usa `check`.
  Molte piattaforme web usano circa -14 LUFS. Tieni il picco sotto -1 dB.

## Stili
styles.json definisce rettangoli in frazioni del fotogramma, origine in basso a sinistra. size è relativa all'altezza. Usa nomi PostScript. Il testo si riduce per entrare nel rettangolo. La sfumatura va dal colore pieno in basso al trasparente in alto. I livelli seguono l'ordine del JSON e il tempo del montaggio finale. fade in secondi agisce su entrata e uscita. Per aggiungere un logo inserisci {"style":"logo","file":"mark.png","start":1,"end":4} in layers. Per cambiare font a una sola scritta aggiungi font al livello. Per un look SDR aggiungi "lut":"look.cube" al progetto. Solo LUT 3D RGB lineari sRGB, dominio 0–1, rosso più veloce, prima dei titoli. Le LUT log o Rec.709 gamma richiedono una conversione.

## Limiti da verificare
AVMutableComposition monta la prima traccia video e il primo audio. In modalità sdr con layout le clip possono avere dimensioni, rotazione e colore diversi. Negli altri casi usa sorgenti omogenee. copy dipende dai fotogrammi chiave. audio esporta M4A. sdr ricodifica in Rec.709 H.264, in MOV o MP4. Se cambia solo l'audio di file H.264 o HEVC interi, il video viene copiato senza ricodificarlo e un file HEVC resta HEVC: imposta fps per ricodificarlo. fps intero opzionale. Rendering con Core Image su Metal, testi e immagini preparati una volta. AVAssetExportSession sceglie l'encoder, senza garanzia hardware.
hlg.json e pq.json richiedono rispettivamente HLG e PQ BT.2020 e usano HEVC. Sperimentali. Il controllo della funzione di trasferimento in uscita non prova profondità 10 bit o fedeltà delle alte luci. Verificare su mire HDR, waveform e monitor HDR prima di lavori finali. Niente Dolby Vision dinamico. In hlg e pq le clip devono avere la stessa curva. Verificare anche la rotazione dei video verticali.

## Prestazioni
bash bench.sh audio.json 4 m4a oppure bash bench.sh copy.json 5. La soglia è un esempio. 1x significa tempo reale. Un riscaldamento e cinque export, mediana minima obbligatoria. time riporta anche CPU e memoria. Per misurare regressioni conserva lo stesso filmato, stili, alimentazione e macchina, usa il 90% della mediana iniziale come soglia. Confronta FFmpeg a parità di qualità, dimensione, fps e contenuti. Per le ventole misura anche Energy Impact e pressione termica su export lunghi. Nessun risultato misurato incluso.

## Verifica su Mac
Dopo `swift build -c release`, esegui `python3 verify-hlg.py input.mov`
con un filmato HLG a 30 fps di almeno 15 secondi.
Il controllo usa FFmpeg e ffprobe per confrontare la luminanza prima e
dopo il taglio, la profondità e il numero di fotogrammi. La soglia è
calibrata su un solo filmato. Con altre cadenze o movimenti rapidi controlla
anche i fotogrammi vicini.

Il compositore Metal conserva i valori HLG e PQ in buffer a 10 bit.
Il rendering usa una cadenza fissa. Specifica `fps` per forzarla.
Per tagli precisi usa la modalità di rendering della sorgente.
In modalità `copy` Illume unisce file HEVC interi senza ricodificarli, se hanno
lo stesso formato e si possono copiare senza rischi. Negli altri montaggi HEVC
avvisa e ricodifica, per evitare riferimenti a immagini esterne al taglio.
Una sola clip in modalità `copy` conserva la traccia originale.

## SDR e video verticali
La modalità `sdr` converte HLG o PQ in Rec.709 con VideoToolbox prima
della LUT e dei titoli. Con `layout` il programma preferisce la traccia
AAC stereo quando disponibile. Senza `layout` conserva la geometria.

Per seguire il volto più grande in una singola ripresa continua:

    swift build -c release
    .build/release/illume-focus input.mov > focus.json

Il file contiene la coordinata orizzontale normalizzata ogni 0,2 s.
Per un montaggio prepara le coordinate sulla linea temporale finale.
Senza `focus` il ritaglio resta centrato. Il formato `landscape`
produce 1920 × 1080 e `reel` produce 1080 × 1920.

    {"mode":"sdr","layout":"reel","focus":"focus.json","fps":30,
     "clips":[{"file":"input.mov"}]}

## Titoli e sottotitoli
Nello stile, `direction: "right"` sposta la parte scura della sfumatura
a destra. Per il testo sono disponibili i font `system-serif` e
`system-semibold` e `outline: true`. `centered: true` centra testi, immagini
e video nel rettangolo. `radius` arrotonda gli angoli di immagini e video.
Nel livello, `highlight: 0` colora d'oro la prima parola.
Usa un livello per ogni intervallo e una riga per livello.
Con `end: 3.5` e `fadeOut: 0.9` il titolo è visibile subito e sfuma
da 2,6 a 3,5 secondi. Se manca `fadeOut`, vale `fade`.

## Stabilizzazione di una ripresa continua

    swift build -c release
    .build/release/illume-stabilize input.mov focus.json portrait.json > motion.json

Usa `motion.json` per il formato orizzontale. Per il video verticale
usa `portrait.json` e imposta `focus` su `focus.json`. Il percorso del
volto serve anche per escludere il soggetto dalla stima dello sfondo.
Senza rilevamento dei volti, usa `.build/release/illume-stabilize input.mov > motion.json`.

Imposta `stabilization` sul file scelto nella ricetta. Usa una sola
clip intera. Il file contiene un campione per fotogramma, con tempo
in secondi, spostamenti in pixel e angolo in radianti. Rigenera il
file per ogni sorgente. Il programma controlla dimensioni e durata,
ma questi dati da soli non identificano il filmato.

L'analisi confronta blocchi di luminanza e stima il movimento comune.
La correzione usa una finestra gaussiana con sigma di 0,6 s, dimezza
lo spostamento e limita la rotazione a 1,5°. Lo zoom è 1,10×.
Per il formato verticale usa anche `focus`. Il compositore applica
rotazione e ritaglio prima di titoli e sottotitoli. Le riprese con
pochi dettagli, stacchi o forti movimenti indipendenti possono dare
stime imprecise. Il filtro non corregge la sfocatura da movimento.

## Confronto degli stimatori di movimento

Per compilare tutti gli stimatori usa l'SDK macOS 26 o successivo.
Senza opzioni resta attivo lo stimatore Swift originale, `baseline`.
Specifica `--estimator` dopo i percorsi per selezionare un'alternativa.

    .build/release/illume-stabilize input.mov focus.json blocchi-verticale.json --estimator motion > blocchi.json
    .build/release/illume-stabilize input.mov focus.json flusso-verticale.json --estimator flow > flusso.json
    .build/release/illume-stabilize input.mov focus.json fluido-verticale.json --estimator smooth > fluido.json
    .build/release/illume-stabilize input.mov focus.json ibrido-verticale.json --estimator hybrid > ibrido.json

- `motion` usa VTMotionEstimationSession, disponibile da macOS 26,
  con blocchi 16 × 16 e ricerca a più passaggi.
- `flow` usa VTFrameProcessor e VTOpticalFlowConfiguration, da macOS
  15.4 sui dispositivi compatibili. Usa la prima revisione e qualità
  normale. Un formato di vettori non supportato interrompe il comando.
- `hybrid` usa lo stimatore Swift su ogni coppia. Se trova pochi punti
  affidabili o un movimento rapido, invia la coppia a Optical Flow.
  Richiede lo stesso supporto di `flow`. Mentre VideoToolbox elabora la
  coppia, Swift analizza fino a tre coppie successive. Se Optical Flow
  restituisce meno di sei vettori validi, conserva la stima Swift.
  Il conteggio delle richieste appare su stderr.
- `smooth` usa lo stesso filtro finale di `hybrid` con il solo stimatore
  Swift. Non avvia una sessione Optical Flow.

I cinque metodi analizzano la stessa luminanza con il lato lungo
di 480 pixel. La selezione dello sfondo, la stima della rotazione, il percorso del volto e la correzione
del ritaglio restano comuni. Ogni metodo genera i due percorsi in una
sola lettura del filmato. Usa file di destinazione nuovi.

I metodi `hybrid` e `smooth` filtrano anche le traslazioni su tre fotogrammi. Nel
formato orizzontale aumentano la correzione dei piccoli movimenti e limitano
lo spostamento aggiuntivo durante le panoramiche. Nel formato verticale
compensano lo spostamento del volto causato dalla rotazione. Lo zoom
resta 1,10×.

Per verificare le direzioni e le unità in entrambi gli orientamenti
su un Mac compatibile, esegui `python3 verify-motion.py .build/release/illume-stabilize`.
Il test usa FFmpeg con libx264 per creare un breve filmato sintetico.

## Livelli animati e video sovrapposti

Aggiungi uno stile a `styles.json` per definire la posizione iniziale e le
dimensioni massime del video. Le coordinate partono dal basso a sinistra.
Il contenuto mantiene le proporzioni originali.

```json
{
  "riquadro": {
    "kind": "video",
    "x": 0.60, "y": 0.52, "width": 0.35, "height": 0.35
  }
}
```

Esempio completo per un video principale di almeno 17 secondi e un
secondo filmato con almeno 11 secondi di video.

```json
{
  "mode": "sdr",
  "fps": 30,
  "clips": [{"file": "input.mov"}],
  "styles": "styles.json",
  "layers": [{
    "style": "riquadro",
    "file": "secondo.mov",
    "start": 9,
    "end": 17,
    "sourceStart": 3,
    "keyframes": [
      {"time": 0, "x": 0.4, "scale": 0.82, "opacity": 0},
      {"time": 0.6, "x": 0, "scale": 1, "opacity": 1, "easing": "smooth"},
      {"time": 7.4, "scale": 1.08},
      {"time": 8, "x": 0.4, "scale": 0.88, "opacity": 0, "easing": "smooth"}
    ]
  }]
}
```

- `start` ed `end` seguono il montaggio finale. Il livello è visibile
  da `start` incluso fino a `end` escluso. `sourceStart` indica quanti
  secondi saltare all'inizio della traccia video del riquadro.
- `keyframes` funziona anche con testo, immagini e sfumature. I valori
  di `time` sono secondi dall'inizio del livello. Devono crescere e
  restare entro la sua durata.
- `x` e `y` sono spostamenti dalla posizione dello stile, espressi come
  frazioni della larghezza e dell'altezza del fotogramma. I valori
  positivi spostano il livello a destra e in alto. `scale` è un fattore
  positivo rispetto al centro del contenuto. `opacity` va da 0 a 1 e
  si moltiplica per l'opacità dello stile e le dissolvenze.
- Ogni proprietà omessa conserva il valore precedente. All'inizio gli
  spostamenti sono zero, scala e opacità sono 1. L'ultimo valore resta
  attivo fino alla fine del livello. `easing` sul punto di arrivo regola
  il tratto precedente. Usa `linear` (predefinito) o `smooth` per
  accelerare e rallentare gradualmente.
- Senza il campo `audio` i video sovrapposti restano muti. Non si ripetono. Se il
  segmento richiesto supera la durata della traccia, il comando fallisce.
  Usa `hold` per tenere fermo l'ultimo fotogramma.
  Per un progetto SDR, Illume converte i riquadri HLG e PQ in Rec.709.
  In uscita HDR, un riquadro HDR deve avere la stessa curva del progetto. I riquadri
  SDR sono accettati, con il bianco a 203 nit.
- I video trasparenti in ProRes 4444 con colore SDR conservano la trasparenza.

Per verificare la sovrapposizione di due filmati a 24 fps su un video
a 30 fps esegui `python3 verify-overlays.py .build/release/illume`.
Il test usa FFmpeg per generare e leggere i filmati di prova.

## Grafiche HyperFrames e Remotion

Un livello può indicare la cartella di un progetto HyperFrames o Remotion con
`"project": "titolo-animato"`. Illume lo fa disegnare allo strumento, che devi
aver già installato, e riusa il risultato finché il progetto non cambia. Per
Remotion indica anche `composition`. Il progetto esegue codice, quindi serve
`--allow-projects`. Usalo solo con progetti di cui ti fidi.

```sh
illume grafica.json finale.mov --allow-projects
```

## Audio dei riquadri

Senza il campo `audio` il riquadro resta muto. Inserisci questo oggetto
in un livello video per attenuare il suo audio quando si sente la traccia
principale. Lo stesso campo alla radice del progetto regola il programma
principale, senza `ducking`. I tempi sono secondi dall'inizio del livello.

```json
{
  "audio": {
    "volume": 0.24,
    "fadeIn": 0.35,
    "fadeOut": 0.45,
    "keyframes": [
      {"time": 1, "volume": 0.24},
      {"time": 4, "volume": 0.32},
      {"time": 7, "volume": 0.24}
    ],
    "ducking": {
      "thresholdDB": -42,
      "floor": 0.12,
      "attack": 0.06,
      "hold": 0.22,
      "release": 0.30
    }
  }
}
```

I volumi sono lineari da 0 a 1. I punti di volume si interpolano in modo
lineare. Le dissolvenze audio sono indipendenti dall'opacità. Il rilevatore
misura l'energia della traccia principale e di quelle con `"voice": true` prima
delle automazioni, in finestre
di 20 ms. Anche il rumore può attivarlo. `floor` moltiplica il livello
impostato. `attack` anticipa l'attenuazione, `hold` unisce le pause brevi
e `release` regola il ritorno al volume normale. Non c'è un limitatore.
Mantieni margine per la somma delle tracce. Per il test con due toni:

    python3 verify-audio.py .build/release/illume

## Pause e revisione

    .build/release/illume pauses filmato.mov tagli.json -50 1.0 0.66
    .build/release/illume tagli.json breve.mov

Il primo comando scrive una ricetta accanto al filmato. Il secondo rende
una copia. I tre parametri facoltativi sono soglia RMS in dBFS, pausa
minima e durata da conservare. Il programma cerca il punto di taglio
tra fotogrammi simili e conserva le pause se la differenza è troppo
grande. Inserisce dissolvenze audio di 12 ms ai lati del taglio.
Controlla i risultati. Un rumore basso non garantisce assenza di parole.
Usa un montaggio già esportato a frequenza costante. Il taglio ricodifica
il video e mantiene titoli e sottotitoli già impressi.

Il comando `review` apre il lettore AVKit e SwiftUI integrato in Illume.
Se hai compilato dai sorgenti, puoi installarlo nel tuo PATH.

    mkdir -p "$HOME/.local/bin"
    install -m 755 .build/release/illume "$HOME/.local/bin/illume"
    illume review filmato.mov 12.5
    illume play
    illume pause
    illume seek 42
    illume status
    illume notes filmato.mov

Il lettore usa una sola finestra per utente. `illume review` senza argomenti
apre la finestra senza cambiare filmato. `seek` mette in pausa.
I comandi restituiscono JSON. Le posizioni sono espresse in secondi.
Durante la scrittura di una nota puoi leggere lo stato, ma non cambiare
filmato o spostare la riproduzione da remoto. Con N
metti in pausa e scrivi o detta una nota. Invio salva accanto al filmato
e riprende la riproduzione se era attiva. Con I imposta l'inizio di
un intervallo prima di N. `Copy for AI` copia le note JSON negli appunti.
Non invia dati a un servizio AI.

### Agenti e MCP

Per registrare il server locale in Claude Code o in Codex, esegui uno di questi
comandi dalla cartella dei tuoi video.

    claude mcp add illume -- "$(command -v illume)" mcp --root "$PWD"
    codex mcp add illume -- "$(command -v illume)" mcp --root "$PWD"

Per altri client MCP configura il percorso di Illume come comando e
`mcp --root CARTELLA` come argomenti. Ripeti `--root` per più cartelle. Senza
`--root` vale la cartella corrente. I progetti HyperFrames e Remotion richiedono
anche `--allow-projects`. Il server comunica tramite stdin e stdout.
Non apre porte di rete. Usa solo client e ricette affidabili. Il processo
ha gli stessi permessi sui file dell'utente. Usa percorsi assoluti.

| Strumento | Argomenti | Risultato |
| --- | --- | --- |
| `guide` | `topic` facoltativo | Come scrivere una ricetta, in inglese |
| `check` | `recipe` | Errori e testi poco leggibili |
| `frame` | `recipe`, `seconds`, `edit` facoltativo | Un fotogramma JPEG |
| `sheet` | `recipe` | Un'immagine con i fotogrammi principali |
| `loudness` | `movie` (anche una ricetta) | LUFS e picco reale |
| `preview` | `recipe`, `seconds` e `edit` facoltativi | Anteprima della ricetta nel lettore |
| `review` | `movie`, `seconds` facoltativo | Apre il lettore o cambia filmato |
| `status`, `play`, `pause` | Nessuno | Stato del lettore |
| `seek` | `seconds` | Posizione richiesta |
| `notes` | `movie` | Note salvate, anche a lettore chiuso |
| `wait_notes` | `movie`, `seconds` facoltativo | Prossima nota senza risposta e `token` |
| `reply` | `movie`, `token`, `text` | Risposta sotto la nota |
| `voices` | `movie`, `output` | WAV stereo dalla media di due microfoni |
| `isolate` | `movie`, `output`, `strength` facoltativo | WAV stereo con la sola voce |
| `pauses` | `movie`, `output` | Nuova ricetta JSON accanto al filmato |
| `render` | `recipe`, `output` | Nuovo file MOV, MP4 o M4A |

Per verificare il protocollo usa `python3 verify-mcp.py .build/release/illume`.
Aggiungi il percorso di un filmato con audio di almeno tre secondi
per provare anche il lettore, la ricerca delle pause e l'esportazione.
Il test cambia il filmato nella finestra attiva e avvia l'audio per un secondo.

## Due microfoni, inquadrature e colore

- `illume voices input.mov voci.wav` centra due microfoni stereo con la media
  dei canali in un nuovo WAV stereo a 24 bit. Controlla la fase prima della
  consegna. Per l'equivalente MCP usa `voices` con `movie` e `output`.
- `illume isolate input.mov pulito.wav` tiene la voce e riduce rumore ed eco
  con il modello incluso in macOS 15 o successivo, senza download né invii.
  Aggiungi un'intensità da 0 a 100 per lasciare un po' di ambiente, per esempio
  `illume isolate input.mov pulito.wav 80`. Il risultato è stereo centrato.
  Toglie anche la musica. Ascolta che non manchino parole prima della consegna.
  Per l'equivalente MCP usa `isolate` con `movie`, `output` e `strength` facoltativo.
- Aggiungi `"soundtrack":"voci.wav"` a ciascuna clip per sostituire l'audio.
  I tempi di taglio si applicano anche al file esterno, che deve partire
  dall'inizio della ripresa e coprire tutto il taglio.
- Con `"layout":"reel"` usa `"shots":[{"time":0,"center":0.3},{"time":3,"center":0.7}]`
  per cambiare persona al secondo 3. Con `"pan":true` nel secondo punto, la
  camera si sposta gradualmente. `"cropZoom":1.2` ingrandisce il ritaglio
  tenendo fisso il bordo superiore. Per due persone sedute sui lati opposti
  puoi usare `"followSpeakers":true` al posto di shots o focus. Vision stima chi
  parla dalle labbra. Controlla i cambi a mano. Se mancano volti usa shots.
- `"mode":"sdr2020"` accetta SDR Rec.2020 a gamma video oppure PQ Rec.2020
  con `"pqLUT":"transfer.cube"`. La seconda via applica il cubo nel dominio
  del segnale PQ prima delle scritte. Non usare il campo lut per tale cubo.
  Illume usa HEVC Main 10 e curva 14 per MOV e MP4. Verifica il file finale.
  Accetta testi, immagini e video sovrapposti SDR.
- Per uniformare una sigla SDR Rec.709 a una puntata PQ, esportala prima con
  `"mode":"pq","convertSDR":true`. Il file intermedio usa HEVC Main 10.
- [Esempi di titolo e sottotitoli](Examples/TalkingHead/README.md).
  Il test completo `verify-mcp.py` richiede un video con audio stereo.

## Conversione

`illume convert input.mov piccolo.mp4 720` riduce un filmato a 720p in HEVC. Usa
`1080` per 1080p e aggiungi una qualità fino a 1 (predefinita 0.6), per esempio
`illume convert input.mov piccolo.mp4 1080 0.65`. I filmati verticali restano
verticali. HDR e colore a 10 bit sono conservati.

## Anteprima senza esportazione

```sh
illume preview progetto.json 4.5
illume preview progetto.json 4.5 '{"index":0,"remove":true}'
illume preview progetto.json 4.5
```

Il secondo comando esclude il primo livello solo in memoria. Il terzo
ripristina il progetto salvato. Durante la riproduzione salva il JSON
per vedere le modifiche. Controlla `revision` e `previewError` con
`illume status`. Premi N per annotare il punto. Dopo un cambio dei tagli
ricontrolla i tempi delle note. Per disattivare un livello anche nel video
esportato usa `"enabled":false`. I comandi `frame` e `stream` inviano
fotogrammi su standard output. Vedi la [guida per gli agenti](docs/review.md#sample-frames-for-an-agent).

## Come dare indicazioni al tuo agente

Apri la ricetta con ⌘O o chiedi all’agente di eseguire `illume preview reel.json 1.25`.
Fai clic sul video per mettere in pausa o riprendere. Premi N e trascina
sul video per disegnare a mano libera. ⇧⌘U annulla l’ultimo tratto.
Scrivi o detta la nota e premi Invio. Il disegno resta nella nota.
**Agent listening** indica che l’agente è in ascolto. **Agent reviewing**
indica che ha ricevuto la nota negli ultimi 90 secondi e non ha ancora risposto.
**Agent paused** indica una pausa scelta da te. **Agent idle** indica che
Illume non rileva attività recente. Per un intervallo premi prima I
e poi N alla fine. Illume salva il testo in `reel.json.notes.json`. Il video
esportato ha note separate. Per ricevere risposte nella finestra, lascia aperta
la sessione e chiedi all’agente di seguire la revisione.

«Per cinque minuti usa wait_notes su reel.json ogni 15 secondi.
Se scade il tempo di attesa, riprova entro i cinque minuti. Per ogni nota
controlla i fotogrammi, mostrami la modifica in anteprima temporanea e usa
reply con il token ricevuto. Fermati in caso di errore o pausa».

Anche le note precedenti senza risposta sono incluse. Con **Stop waiting**
(⇧⌘L) sospendi lo scambio. Se modifichi una nota, la risposta viene rimossa.
Illume non può riattivare una chat chiusa.

In chat scrivi «Leggi le note di reel.json. Fammi vedere la versione
senza titolo a 1,25 secondi. Conserva i sottotitoli e la pausa. Non esportare».
L’agente può leggere le note con `illume notes reel.json` o tramite MCP. Se non
ha accesso ai file, usa **Copy for AI** e incolla il testo in chat.
[Prova l’esempio](Examples/TalkingHead/README.md#try-a-feedback-round).

I pulsanti mostrano le scorciatoie. Usa Spazio per la riproduzione, ← e →
per un fotogramma alla volta e M per l’audio. Apri il pannello con ⌥⌘F.
I tasti da 1 a 9 portano alle prime nove note in ordine di tempo. Aggiungi
⌥ per modificarle. Usa ⇧⌘R per mostrare il file nel Finder e ⇧⌘C per copiare
le note. Sulla linea del tempo i punti indicano le note e le barre gli intervalli.
