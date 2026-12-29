# Misure

Benchmark di riferimento e prove scartate. Servono a non rifare misure già fatte: i numeri
valgono solo per confronti dentro la stessa serie. Com'è fatto ciò che si misura:
[architettura.md](architettura.md).

## Scheduler, miniature e decode

Macchina: i5-6200U (2 core fisici, 4 logici), 7,8 GB di RAM, Linux 7.3 (CachyOS),
Zig 0.17.0, build **ReleaseSafe**. Ogni esecuzione è un processo a sé con `HOME`
vuota (cache dei plugin fredde); gli scenari si alternano a ogni round; si riportano
le mediane. CPU = `getrusage` e contatori `perf_event_open` letti dal processo stesso
(`src/perfcount.zig`, solo user space: con `perf_event_paranoid=2` cambi di contesto
del kernel e migrazioni dei thread non sono accessibili). La macchina è rumorosa (lo
stesso scenario varia fino a 4× fra un round e l'altro con altri programmi aperti):
contano i confronti dentro la stessa serie alternata.

Miniature, 70 file reali (PNG, JPEG, WebP, GIF, BMP, SVG, PDF, video), cache fredda,
5 round:

| | seq | 1 job | 2 job | 3 job | 4 job |
|---|---|---|---|---|---|
| tempo | 5,0 s | 4,5 s | **2,1 s** | 2,3 s | 2,3 s |
| CPU | 4,8 s | 4,4 s | 4,1 s | 5,7 s | 5,8 s |
| RSS massima | 447 MB | 445 MB | 489 MB | 498 MB | 517 MB |
| apertura di un JPEG 2048² durante le miniature (da solo: 125 ms) | — | 124 ms | 186 ms | 170 ms | 261 ms |

Le miniature sono identiche (stesso hash) in tutti gli scenari. 16 WebP: 330 ms in
sequenza, 167 ms con 2 job (prima, via ImageMagick: ~4,8 s e 2 file falliti). Su
cartelle di soli file "pesanti" (immagini oltre 8 MiB, PDF) il parallelo non accelera
né rallenta: sono serializzati di proposito. Con la cache calda la cartella si riempie
in 60–85 ms. Default 2 job: oltre non si guadagna tempo, si spende il 40% di CPU in
più e con 4 job l'apertura di un file raddoppia. (La riga dell'apertura file è stata
misurata prima del WebP nativo.)

Decode di un GLB in primo piano con altri 3 in sfondo, 8 round, rispetto alla
versione senza scheduler: apertura **−44%** (644 → 362 ms, migliore in 8 round su 8),
CPU pari alla versione vecchia con 3 worker (cicli +0,0%), −3% con 1 worker
(`perf stat`, 8 round). Lo scheduler non aggiunge istruzioni: a parità di lavoro il
conteggio è identico entro lo 0,005%. Il +2–3% misurato in un primo tempo era
lavoro duplicato della cache mesh coarse: `meshcache.writeCoarse` controllava se il
file esisteva, ma lo scrive su un thread staccato, quindi due decode ravvicinati
dello stesso GLB serializzavano entrambi. Ora un registro delle chiavi in scrittura
lo impedisce: le istruzioni sono −1,3% rispetto alla versione vecchia e identiche
in ogni esecuzione (prima variavano del 2% a seconda dei tempi).

## Prestazioni della GUI (novembre 2026)

Stessa macchina, Zig 0.17.1, ReleaseSafe, sway headless (pixman), `HOME` vuota per ogni
esecuzione. I tempi vengono da una sonda temporanea (mai committata) che stampa primo
frame, fasi decode/prep/apply, navigazione e compose per frame. Serie finale alternata
fra la 0.4.0 (`dab62e1`) e i quattro interventi (`fde4917`…`e50c3df`), 5 round,
mediana [min–max], carico 0,9–2,4 con una VM di un'altra sessione su un core. Le
misure per singolo intervento sono nei messaggi di commit.

| scenario | 0.4.0 | dopo |
|---|---|---|
| apertura JPEG 2048², primo frame | 313 [287–399] ms | **163** [124–252] ms |
| apertura PNG enorme | 2510 [2476–3571] ms | **2040** [1978–2112] ms |
| apertura markdown da 641 KB | 174 [156–235] ms | **104** [96–115] ms |
| apertura glb a freddo (4 texture 1024²), fase prep | 433 [416–693] ms | **236** [225–272] ms |
| relayout del markdown allo zoom | 157 [132–221] ms | **109** [87–183] ms |
| frecce: markdown | 193 [156–370] ms | **141** [108–242] ms |
| frecce: immagine non precaricata | 301 [81–647] ms | **232** [103–597] ms |
| miniature con cache calda (57 file, 2 job) | 2547 [1993–3053] ms | **38** [18–53] ms |

La riga delle miniature viene dalla serie del suo commit (`bench-thumbnails`, 5 round
alternati). Con la cache calda costano anche meno CPU (2481 → 38 ms) e meno RSS (353 →
91 MB): prima le miniature quadrate 256×256 non si rileggevano mai dalla cache. Il primo
frame del glb segue di poco (1304 → 1267 ms), perché in questa serie dominava la fase
apply (~600 ms, GPU), uguale prima e dopo. In un'altra finestra, con apply a ~200 ms,
lo stesso intervento ha portato il primo frame da 1119 a 864 ms. Restano nella
dispersione l'apertura di testo, CSV, PDF e archivi, il compose per frame (zoom di
immagini: serie mirata di 8 round, 11,6 contro 11,3 ms), la CPU a riposo e la RSS. Le
uscite non cambiano di un byte: pixel decodificati (con e senza `ZUER_GUI=1`), miniature,
PDF di stampa e file `.vtc` sono identici alla 0.4.0.

Provati e scartati, perché il guadagno non usciva dal rumore:
- conversione RGB→RGBA più veloce: il ciclo vale ~6 ms, il resto è l'allocatore, che in
  ReleaseSafe azzera e non riusa;
- bilineare di `composeFrame` a due canali per moltiplicazione: il compilatore vettorizza
  già il ciclo, la variante è più lenta del 14%;
- tabelle di colonna precalcolate per frame: +2,5%.

