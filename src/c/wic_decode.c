/* Windows Imaging Component: il codec immagine DI SISTEMA di Windows, il ripiego
 * per i formati che stb_image/libwebp/nanosvg non coprono (TIFF, ICO particolari,
 * JPEG XR, DDS e, se le estensioni sono installate, HEIC/AVIF) — e il percorso di
 * decodifica già ridotta per i JPEG grandi (> max_dim) tramite la riduzione DCT
 * nativa di `IWICBitmapSourceTransform`. Compilato solo per Windows.
 *
 * Pixel in uscita: RGBA 8 bit NON premoltiplicati, malloc (zuer_img_free).
 * `orig_w`/`orig_h`: dimensioni originali del fotogramma (anche quando ridotto).
 * `max_dim`: lato lungo richiesto (0 = disattiva la riduzione nativa).
 * `require_scaled`: se != 0 e il codec non offre una riduzione nativa valida
 *   (lato lungo >= max_dim e strettamente minore dell'originale), ritorna -1
 *   senza decodificare a piena risoluzione (così il chiamante ripiega su stb).
 * Ritorno: 0 riuscito, -1 formato non riconosciuto/errore, -2 memoria,
 * -3 immagine oltre `max_pixels`, -4 COM/WIC non disponibili. */
#define COBJMACROS
#define WIN32_LEAN_AND_MEAN
#include <windows.h>
#include <objbase.h>
#include <wincodec.h>
#include <stdint.h>
#include <stdlib.h>
#include <string.h>

/* GUID definiti qui: niente dipendenza da libuuid/windowscodecs per i simboli. */
static const GUID zCLSID_WICImagingFactory = {0xcacaf262, 0x9370, 0x4615, {0xa1, 0x3b, 0x9f, 0x55, 0x39, 0xda, 0x4c, 0x0a}};
static const GUID zIID_IWICImagingFactory = {0xec5ec8a9, 0xc395, 0x4314, {0x9c, 0x77, 0x54, 0xd7, 0xa9, 0x35, 0xff, 0x70}};
static const GUID zIID_IWICBitmapSourceTransform = {0x3b16811b, 0x6a43, 0x4ec9, {0xb7, 0x13, 0x3d, 0x5a, 0x0c, 0x13, 0xb9, 0x40}};

static const GUID zGUID_WICPixelFormat8bppGray = {0x6fddc324, 0x4e03, 0x4bfe, {0xb1, 0x85, 0x3d, 0x77, 0x76, 0x8d, 0xc9, 0x08}};
static const GUID zGUID_WICPixelFormat16bppBGR555 = {0x6fddc324, 0x4e03, 0x4bfe, {0xb1, 0x85, 0x3d, 0x77, 0x76, 0x8d, 0xc9, 0x09}};
static const GUID zGUID_WICPixelFormat16bppBGR565 = {0x6fddc324, 0x4e03, 0x4bfe, {0xb1, 0x85, 0x3d, 0x77, 0x76, 0x8d, 0xc9, 0x0a}};
static const GUID zGUID_WICPixelFormat16bppGray = {0x6fddc324, 0x4e03, 0x4bfe, {0xb1, 0x85, 0x3d, 0x77, 0x76, 0x8d, 0xc9, 0x0b}};
static const GUID zGUID_WICPixelFormat24bppBGR = {0x6fddc324, 0x4e03, 0x4bfe, {0xb1, 0x85, 0x3d, 0x77, 0x76, 0x8d, 0xc9, 0x0c}};
static const GUID zGUID_WICPixelFormat24bppRGB = {0x6fddc324, 0x4e03, 0x4bfe, {0xb1, 0x85, 0x3d, 0x77, 0x76, 0x8d, 0xc9, 0x0d}};
static const GUID zGUID_WICPixelFormat32bppBGR = {0x6fddc324, 0x4e03, 0x4bfe, {0xb1, 0x85, 0x3d, 0x77, 0x76, 0x8d, 0xc9, 0x0e}};
static const GUID zGUID_WICPixelFormat32bppBGRA = {0x6fddc324, 0x4e03, 0x4bfe, {0xb1, 0x85, 0x3d, 0x77, 0x76, 0x8d, 0xc9, 0x0f}};
static const GUID zGUID_WICPixelFormat32bppPBGRA = {0x6fddc324, 0x4e03, 0x4bfe, {0xb1, 0x85, 0x3d, 0x77, 0x76, 0x8d, 0xc9, 0x10}};
static const GUID zGUID_WICPixelFormat32bppRGB = {0xd98c6b95, 0x3efe, 0x47d6, {0xbb, 0x25, 0xeb, 0x17, 0x48, 0xab, 0x0c, 0xf1}};
static const GUID zGUID_WICPixelFormat32bppRGBA = {0xf5c7ad2d, 0x6a8d, 0x43dd, {0xa7, 0xa8, 0xa2, 0x99, 0x35, 0x26, 0x1a, 0xe9}};
static const GUID zGUID_WICPixelFormat32bppPRGBA = {0x3cc4a650, 0xa527, 0x4d37, {0xa9, 0x16, 0x31, 0x42, 0xc7, 0xeb, 0xed, 0xba}};
static const GUID zGUID_WICPixelFormat32bppBGR101010 = {0x6fddc324, 0x4e03, 0x4bfe, {0xb1, 0x85, 0x3d, 0x77, 0x76, 0x8d, 0xc9, 0x14}};
static const GUID zGUID_WICPixelFormat48bppRGB = {0x6fddc324, 0x4e03, 0x4bfe, {0xb1, 0x85, 0x3d, 0x77, 0x76, 0x8d, 0xc9, 0x15}};
static const GUID zGUID_WICPixelFormat48bppBGR = {0xe605a384, 0xb468, 0x46ce, {0xbb, 0x2e, 0x36, 0xf1, 0x80, 0xe6, 0x43, 0x13}};
static const GUID zGUID_WICPixelFormat64bppRGB = {0xa1182111, 0x186d, 0x4d42, {0xbc, 0x6a, 0x9c, 0x83, 0x03, 0xa8, 0xdf, 0xf9}};
static const GUID zGUID_WICPixelFormat64bppPRGBA = {0x6fddc324, 0x4e03, 0x4bfe, {0xb1, 0x85, 0x3d, 0x77, 0x76, 0x8d, 0xc9, 0x17}};
static const GUID zGUID_WICPixelFormat64bppPBGRA = {0x8c518e8e, 0xa4ec, 0x468b, {0xae, 0x70, 0xc9, 0xa3, 0x5a, 0x9c, 0x55, 0x30}};

/* Dichiarazione COM esplicita di IWICBitmapSourceTransform: assente nel
 * `wincodec.h` di mingw-w64 distribuito con Zig. Ordine vtable ufficiale SDK
 * Windows (dopo IUnknown): CopyPixels, GetClosestSize, GetClosestPixelFormat,
 * DoesSupportTransform. */
typedef struct zIWICBitmapSourceTransform zIWICBitmapSourceTransform;

typedef struct zIWICBitmapSourceTransformVtbl {
    HRESULT (STDMETHODCALLTYPE *QueryInterface)(zIWICBitmapSourceTransform *This, REFIID riid, void **ppvObject);
    ULONG (STDMETHODCALLTYPE *AddRef)(zIWICBitmapSourceTransform *This);
    ULONG (STDMETHODCALLTYPE *Release)(zIWICBitmapSourceTransform *This);
    HRESULT (STDMETHODCALLTYPE *CopyPixels)(
        zIWICBitmapSourceTransform *This,
        const WICRect *prc,
        UINT uiWidth,
        UINT uiHeight,
        const WICPixelFormatGUID *pguidDstFormat,
        WICBitmapTransformOptions dstTransform,
        UINT nStride,
        UINT cbBufferSize,
        BYTE *pbBuffer);
    HRESULT (STDMETHODCALLTYPE *GetClosestSize)(
        zIWICBitmapSourceTransform *This,
        UINT *puiWidth,
        UINT *puiHeight);
    HRESULT (STDMETHODCALLTYPE *GetClosestPixelFormat)(
        zIWICBitmapSourceTransform *This,
        WICPixelFormatGUID *pguidDstFormat);
    HRESULT (STDMETHODCALLTYPE *DoesSupportTransform)(
        zIWICBitmapSourceTransform *This,
        WICBitmapTransformOptions dstTransform,
        BOOL *pfIsSupported);
} zIWICBitmapSourceTransformVtbl;

struct zIWICBitmapSourceTransform {
    const zIWICBitmapSourceTransformVtbl *lpVtbl;
};

#define zIWICBitmapSourceTransform_Release(This) (This)->lpVtbl->Release(This)
#define zIWICBitmapSourceTransform_CopyPixels(This, prc, w, h, fmt, xf, st, cb, buf) \
    (This)->lpVtbl->CopyPixels((This), (prc), (w), (h), (fmt), (xf), (st), (cb), (buf))
#define zIWICBitmapSourceTransform_GetClosestSize(This, pw, ph) \
    (This)->lpVtbl->GetClosestSize((This), (pw), (ph))
#define zIWICBitmapSourceTransform_GetClosestPixelFormat(This, pfmt) \
    (This)->lpVtbl->GetClosestPixelFormat((This), (pfmt))

static int guid_eq(const GUID *a, const GUID *b) {
    return memcmp(a, b, sizeof(GUID)) == 0;
}

/* Formati sorgente opachi (niente alpha, niente palette, niente CMYK/float)
 * sicuri per la riduzione nativa via `IWICBitmapSourceTransform`. */
static int is_opaque_src_fmt(const GUID *fmt) {
    return guid_eq(fmt, &zGUID_WICPixelFormat24bppBGR) ||
           guid_eq(fmt, &zGUID_WICPixelFormat24bppRGB) ||
           guid_eq(fmt, &zGUID_WICPixelFormat32bppBGR) ||
           guid_eq(fmt, &zGUID_WICPixelFormat32bppRGB) ||
           guid_eq(fmt, &zGUID_WICPixelFormat8bppGray) ||
           guid_eq(fmt, &zGUID_WICPixelFormat16bppGray) ||
           guid_eq(fmt, &zGUID_WICPixelFormat48bppRGB) ||
           guid_eq(fmt, &zGUID_WICPixelFormat48bppBGR) ||
           guid_eq(fmt, &zGUID_WICPixelFormat64bppRGB) ||
           guid_eq(fmt, &zGUID_WICPixelFormat16bppBGR555) ||
           guid_eq(fmt, &zGUID_WICPixelFormat16bppBGR565) ||
           guid_eq(fmt, &zGUID_WICPixelFormat32bppBGR101010);
}

/* Formati sorgente con alpha già premoltiplicata: la media in riduzione non
 * introduce aloni scuri lungo i bordi trasparenti. I formati con alpha non
 * premoltiplicata e i formati a palette restano fuori da `IWICBitmapSourceTransform`
 * e passano dal percorso standard + `resizeToFit` pesato per alpha. */
static int is_premul_alpha_src_fmt(const GUID *fmt) {
    return guid_eq(fmt, &zGUID_WICPixelFormat32bppPBGRA) ||
           guid_eq(fmt, &zGUID_WICPixelFormat32bppPRGBA) ||
           guid_eq(fmt, &zGUID_WICPixelFormat64bppPBGRA) ||
           guid_eq(fmt, &zGUID_WICPixelFormat64bppPRGBA);
}

typedef enum {
    DST_UNSUPPORTED = 0,
    DST_8_GRAY,
    DST_24_RGB,
    DST_24_BGR,
    DST_32_RGBX, /* RGBA/RGB con sorgente opaca -> forza A=255 */
    DST_32_BGRX, /* BGRA/BGR con sorgente opaca -> scambia R/B e forza A=255 */
    DST_32_PRGBA,
    DST_32_PBGRA,
} DstKind;

static DstKind classify_dst_fmt(const GUID *fmt, int is_opaque) {
    if (is_opaque) {
        if (guid_eq(fmt, &zGUID_WICPixelFormat24bppBGR)) return DST_24_BGR;
        if (guid_eq(fmt, &zGUID_WICPixelFormat24bppRGB)) return DST_24_RGB;
        if (guid_eq(fmt, &zGUID_WICPixelFormat8bppGray)) return DST_8_GRAY;
        if (guid_eq(fmt, &zGUID_WICPixelFormat32bppRGBA) || guid_eq(fmt, &zGUID_WICPixelFormat32bppRGB)) return DST_32_RGBX;
        if (guid_eq(fmt, &zGUID_WICPixelFormat32bppBGRA) || guid_eq(fmt, &zGUID_WICPixelFormat32bppBGR)) return DST_32_BGRX;
        return DST_UNSUPPORTED;
    }
    if (guid_eq(fmt, &zGUID_WICPixelFormat32bppPRGBA)) return DST_32_PRGBA;
    if (guid_eq(fmt, &zGUID_WICPixelFormat32bppPBGRA)) return DST_32_PBGRA;
    return DST_UNSUPPORTED;
}

static size_t dst_bpp(DstKind kind) {
    switch (kind) {
    case DST_8_GRAY: return 1;
    case DST_24_RGB:
    case DST_24_BGR: return 3;
    case DST_32_RGBX:
    case DST_32_BGRX:
    case DST_32_PRGBA:
    case DST_32_PBGRA: return 4;
    default: return 0;
    }
}

/* Converte sul posto il buffer decodificato (`raw_stride` byte/riga) in RGBA32
 * straight (`tw * 4` byte/riga). Poiché `raw_stride <= tw * 4` per ogni `tw >= 1`,
 * la scansione all'indietro per i formati 1/3 bpp non sovrascrive mai dati non
 * ancora letti. */
static void convert_inplace_to_rgba(unsigned char *px, UINT tw, UINT th, size_t raw_stride, DstKind kind) {
    size_t dst_stride = (size_t)tw * 4u;
    switch (kind) {
    case DST_24_BGR:
        for (UINT y = th; y-- > 0;) {
            const unsigned char *srow = px + (size_t)y * raw_stride;
            unsigned char *drow = px + (size_t)y * dst_stride;
            for (UINT x = tw; x-- > 0;) {
                const unsigned char *s = srow + (size_t)x * 3u;
                unsigned char *d = drow + (size_t)x * 4u;
                unsigned char b = s[0], g = s[1], r = s[2];
                d[0] = r; d[1] = g; d[2] = b; d[3] = 255;
            }
        }
        break;
    case DST_24_RGB:
        for (UINT y = th; y-- > 0;) {
            const unsigned char *srow = px + (size_t)y * raw_stride;
            unsigned char *drow = px + (size_t)y * dst_stride;
            for (UINT x = tw; x-- > 0;) {
                const unsigned char *s = srow + (size_t)x * 3u;
                unsigned char *d = drow + (size_t)x * 4u;
                unsigned char r = s[0], g = s[1], b = s[2];
                d[0] = r; d[1] = g; d[2] = b; d[3] = 255;
            }
        }
        break;
    case DST_8_GRAY:
        for (UINT y = th; y-- > 0;) {
            const unsigned char *srow = px + (size_t)y * raw_stride;
            unsigned char *drow = px + (size_t)y * dst_stride;
            for (UINT x = tw; x-- > 0;) {
                unsigned char v = srow[x];
                unsigned char *d = drow + (size_t)x * 4u;
                d[0] = v; d[1] = v; d[2] = v; d[3] = 255;
            }
        }
        break;
    case DST_32_RGBX: {
        size_t n = (size_t)tw * (size_t)th;
        for (size_t i = 0; i < n; i++) px[i * 4u + 3u] = 255;
        break;
    }
    case DST_32_BGRX: {
        size_t n = (size_t)tw * (size_t)th;
        for (size_t i = 0; i < n; i++) {
            unsigned char *d = px + i * 4u;
            unsigned char b = d[0], r = d[2];
            d[0] = r; d[2] = b; d[3] = 255;
        }
        break;
    }
    case DST_32_PRGBA:
    case DST_32_PBGRA: {
        int swap_rb = (kind == DST_32_PBGRA);
        size_t n = (size_t)tw * (size_t)th;
        for (size_t i = 0; i < n; i++) {
            unsigned char *d = px + i * 4u;
            unsigned char r = swap_rb ? d[2] : d[0];
            unsigned char g = d[1];
            unsigned char b = swap_rb ? d[0] : d[2];
            unsigned char a = d[3];
            if (a == 0) {
                d[0] = 0; d[1] = 0; d[2] = 0; d[3] = 0;
            } else if (a < 255) {
                unsigned ur = ((unsigned)r * 255u + (unsigned)a / 2u) / (unsigned)a;
                unsigned ug = ((unsigned)g * 255u + (unsigned)a / 2u) / (unsigned)a;
                unsigned ub = ((unsigned)b * 255u + (unsigned)a / 2u) / (unsigned)a;
                d[0] = (unsigned char)(ur > 255u ? 255u : ur);
                d[1] = (unsigned char)(ug > 255u ? 255u : ug);
                d[2] = (unsigned char)(ub > 255u ? 255u : ub);
                d[3] = a;
            } else {
                d[0] = r; d[1] = g; d[2] = b; d[3] = 255;
            }
        }
        break;
    }
    default:
        break;
    }
}

/* Sceglie la più piccola taglia nativa offerta da `IWICBitmapSourceTransform`
 * con lato lungo >= `max_dim` e strettamente inferiore a `fw x fh` (mai
 * ingrandire). Ritorna 1 se trovata (`*out_tw`, `*out_th`), 0 altrimenti. */
static int pick_native_scaled_size(zIWICBitmapSourceTransform *xform, UINT fw, UINT fh, UINT max_dim, int max_pixels, UINT *out_tw, UINT *out_th) {
    if (max_dim == 0 || (fw <= max_dim && fh <= max_dim)) return 0;
    double long_side = (double)(fw > fh ? fw : fh);
    double scale = (double)max_dim / long_side;
    UINT want_w = (UINT)(fw * scale + 0.5);
    UINT want_h = (UINT)(fh * scale + 0.5);
    if (want_w < 1) want_w = 1;
    if (want_h < 1) want_h = 1;

    UINT tw = want_w, th = want_h;
    if (FAILED(zIWICBitmapSourceTransform_GetClosestSize(xform, &tw, &th)) || tw == 0 || th == 0) return 0;

    /* Alcuni codec arrotondano al multiplo più vicino, potenzialmente sotto `max_dim`:
     * se succede, proviamo il gradino successivo (2×) per restare >= `max_dim`. */
    if (tw < max_dim && th < max_dim) {
        UINT tw2 = want_w <= fw / 2 ? want_w * 2 : fw;
        UINT th2 = want_h <= fh / 2 ? want_h * 2 : fh;
        if (FAILED(zIWICBitmapSourceTransform_GetClosestSize(xform, &tw2, &th2)) || tw2 == 0 || th2 == 0) return 0;
        tw = tw2;
        th = th2;
    }

    if (tw > fw || th > fh) return 0;                    /* mai ingrandire */
    if (tw == fw && th == fh) return 0;                  /* nessuna riduzione */
    if (tw < max_dim && th < max_dim) return 0;          /* troppo piccola rispetto a max_dim */
    if ((uint64_t)tw * (uint64_t)th > (uint64_t)max_pixels) return 0;

    *out_tw = tw;
    *out_th = th;
    return 1;
}

/* Formati float/half di WIC:
 * - per i contenitori HEIF/AVIF (`is_heif`), un frame float è scRGB lineare: se il
 *   chiamante passa `hdr_rows` i campioni half vanno a lui, che mappa i toni (#23);
 *   altrimenti `IWICFormatConverter` verso 32bppRGBA. In tutti e due i casi il
 *   risultato è già sRGB (`already_srgb = 1`);
 * - per i TIFF float/half (`is_tiff`), `IWICFormatConverter` verso 32bppRGBA
 *   applicherebbe una curva sRGB indebita ai campioni del file (ignorando il
 *   profilo ICC): leggiamo i campioni direttamente dal frame con `CopyPixels`
 *   e quantizziamo linearmente a 8 bit lasciando `already_srgb = 0` così
 *   `toSrgb` applica il profilo ICC;
 * - per tutti gli altri formati resta il percorso standard `IWICFormatConverter`
 *   verso `32bppRGBA` con `already_srgb = 0`. */
typedef struct {
    GUID guid;
    int channels;      /* 3 = RGB, 4 = RGBA / RGBX */
    int is_half;       /* 0 = f32, 1 = IEEE 754 binary16 */
    int has_alpha;     /* 1 se il 4° canale è alpha (0 = padding X) */
    int premultiplied; /* 1 se RGB è premoltiplicato per alpha */
} FloatFmt;

static const FloatFmt zWICFloatFormats[] = {
    {{0x6fddc324, 0x4e03, 0x4bfe, {0xb1, 0x85, 0x3d, 0x77, 0x76, 0x8d, 0xc9, 0x19}}, 4, 0, 1, 0}, /* 128bppRGBAFloat */
    {{0x6fddc324, 0x4e03, 0x4bfe, {0xb1, 0x85, 0x3d, 0x77, 0x76, 0x8d, 0xc9, 0x1a}}, 4, 0, 1, 1}, /* 128bppPRGBAFloat */
    {{0x6fddc324, 0x4e03, 0x4bfe, {0xb1, 0x85, 0x3d, 0x77, 0x76, 0x8d, 0xc9, 0x1b}}, 4, 0, 0, 0}, /* 128bppRGBFloat */
    {{0xe3fed78f, 0xe8db, 0x4acf, {0x84, 0xc1, 0xe9, 0x7f, 0x61, 0x36, 0xb3, 0x27}}, 3, 0, 0, 0}, /* 96bppRGBFloat */
    {{0x6fddc324, 0x4e03, 0x4bfe, {0xb1, 0x85, 0x3d, 0x77, 0x76, 0x8d, 0xc9, 0x3a}}, 4, 1, 1, 0}, /* 64bppRGBAHalf */
    {{0x58ad26c2, 0xc623, 0x4d9d, {0xb3, 0x20, 0x38, 0x7e, 0x49, 0xf8, 0xc4, 0x42}}, 4, 1, 1, 1}, /* 64bppPRGBAHalf */
    {{0x6fddc324, 0x4e03, 0x4bfe, {0xb1, 0x85, 0x3d, 0x77, 0x76, 0x8d, 0xc9, 0x42}}, 4, 1, 0, 0}, /* 64bppRGBHalf */
    {{0x6fddc324, 0x4e03, 0x4bfe, {0xb1, 0x85, 0x3d, 0x77, 0x76, 0x8d, 0xc9, 0x3b}}, 3, 1, 0, 0}, /* 48bppRGBHalf */
};

static const FloatFmt *find_float_fmt(const GUID *fmt) {
    for (size_t i = 0; i < sizeof(zWICFloatFormats) / sizeof(zWICFloatFormats[0]); i++) {
        if (memcmp(fmt, &zWICFloatFormats[i].guid, sizeof(GUID)) == 0) return &zWICFloatFormats[i];
    }
    return NULL;
}

static float half_to_float(uint16_t h) {
    uint32_t sign = (uint32_t)(h & 0x8000u) << 16;
    uint32_t exp = (h >> 10) & 0x1fu;
    uint32_t mant = h & 0x03ffu;
    uint32_t bits;
    if (exp == 0) {
        if (mant == 0) {
            bits = sign;
        } else {
            exp = 1;
            while ((mant & 0x0400u) == 0) { mant <<= 1; exp--; }
            mant &= 0x03ffu;
            bits = sign | ((exp + 112u) << 23) | (mant << 13);
        }
    } else if (exp == 31) {
        bits = sign | 0x7f800000u | (mant << 13);
    } else {
        bits = sign | ((exp + 112u) << 23) | (mant << 13);
    }
    float f;
    memcpy(&f, &bits, sizeof(f));
    return f;
}

static unsigned char float_to_u8(float v) {
    if (!(v > 0.0f)) return 0; /* 0, negativi e NaN */
    if (v >= 1.0f) return 255;
    return (unsigned char)(v * 255.0f + 0.5f);
}

/* Vero se il codec dichiara sRGB i pixel che consegna. Quello HEIF/AVIF lo fa quando i
 * colori sono scritti come codici (`nclx`), e li ha già convertiti lui: rifarlo li
 * renderebbe troppo saturi. Con un profilo ICC consegna invece i valori del file e il
 * profilo, e la conversione tocca a noi. */
static int frame_is_srgb(IWICImagingFactory *fac, IWICBitmapFrameDecode *fr) {
    IWICColorContext *cc = NULL;
    UINT n = 0;
    int yes = 0;
    if (FAILED(IWICBitmapFrameDecode_GetColorContexts(fr, 0, NULL, &n)) || n != 1) return 0;
    if (FAILED(IWICImagingFactory_CreateColorContext(fac, &cc))) return 0;
    if (SUCCEEDED(IWICBitmapFrameDecode_GetColorContexts(fr, 1, &cc, &n))) {
        WICColorContextType type = WICColorContextUninitialized;
        UINT space = 0;
        yes = SUCCEEDED(IWICColorContext_GetType(cc, &type)) && type == WICColorContextExifColorSpace &&
              SUCCEEDED(IWICColorContext_GetExifColorSpace(cc, &space)) && space == 1;
    }
    IWICColorContext_Release(cc);
    return yes;
}

/* Riceve `n` pixel RGBA half (scRGB lineare) e scrive `n` pixel RGBA a 8 bit sRGB. */
typedef void (*zuer_hdr_rows)(void *ctx, const uint16_t *src, unsigned char *dst, size_t n);

int zuer_wic_rgba(
    const uint8_t *data,
    size_t len,
    int max_pixels,
    int max_dim,
    int require_scaled,
    int is_heif,
    int is_tiff,
    unsigned char **out,
    int *w,
    int *h,
    int *orig_w,
    int *orig_h,
    int *already_srgb,
    zuer_hdr_rows hdr_rows,
    void *hdr_ctx
) {
    *out = NULL;
    if (orig_w) *orig_w = 0;
    if (orig_h) *orig_h = 0;
    if (already_srgb) *already_srgb = 0;
    if (len == 0 || len > 0x7fffffff || max_pixels <= 0) return -1;
    /* Il worker del plugin è un thread qualunque: MTA. Se il thread fosse già STA
     * (RPC_E_CHANGED_MODE) WIC funziona comunque, ma allora non tocca a noi
     * chiamare CoUninitialize. */
    HRESULT hi = CoInitializeEx(NULL, COINIT_MULTITHREADED);
    int uninit = SUCCEEDED(hi);
    int rc = -1;
    IWICImagingFactory *fac = NULL;
    IWICStream *st = NULL;
    IWICBitmapDecoder *dec = NULL;
    IWICBitmapFrameDecode *fr = NULL;
    zIWICBitmapSourceTransform *xform = NULL;
    IWICFormatConverter *cv = NULL;

    if (FAILED(CoCreateInstance(&zCLSID_WICImagingFactory, NULL, CLSCTX_INPROC_SERVER, &zIID_IWICImagingFactory, (void **)&fac))) {
        rc = -4;
        goto done;
    }
    if (FAILED(IWICImagingFactory_CreateStream(fac, &st))) goto done;
    if (FAILED(IWICStream_InitializeFromMemory(st, (BYTE *)data, (DWORD)len))) goto done;
    if (FAILED(IWICImagingFactory_CreateDecoderFromStream(fac, (IStream *)st, NULL, WICDecodeMetadataCacheOnDemand, &dec))) goto done;
    if (FAILED(IWICBitmapDecoder_GetFrame(dec, 0, &fr))) goto done;

    WICPixelFormatGUID src_fmt;
    int have_src_fmt = SUCCEEDED(IWICBitmapFrameDecode_GetPixelFormat(fr, &src_fmt));
    const FloatFmt *ff = have_src_fmt ? find_float_fmt(&src_fmt) : NULL;
    if (is_heif && already_srgb && (ff || frame_is_srgb(fac, fr))) *already_srgb = 1;

    UINT fw = 0, fh = 0;
    if (FAILED(IWICBitmapFrameDecode_GetSize(fr, &fw, &fh)) || fw == 0 || fh == 0) goto done;
    if ((uint64_t)fw * (uint64_t)fh > (uint64_t)max_pixels) { rc = -3; goto done; }

    /* Percorso ridotto nativo via IWICBitmapSourceTransform (riduzione DCT per
     * i JPEG e riduzione nativa dei frame che la offrono). Esclusi i formati
     * float/half (ramo TIFF float/half e HEIF scRGB #23), i formati a palette
     * e i formati con alpha non premoltiplicata. */
    if (max_dim > 0 && !ff && have_src_fmt && (fw > (UINT)max_dim || fh > (UINT)max_dim)) {
        int src_opaque = is_opaque_src_fmt(&src_fmt);
        int src_premul = !src_opaque && is_premul_alpha_src_fmt(&src_fmt);
        if ((src_opaque || src_premul) &&
            SUCCEEDED(IWICBitmapFrameDecode_QueryInterface(fr, &zIID_IWICBitmapSourceTransform, (void **)&xform)) &&
            xform != NULL) {
            UINT tw = 0, th = 0;
            if (pick_native_scaled_size(xform, fw, fh, (UINT)max_dim, max_pixels, &tw, &th)) {
                WICPixelFormatGUID dst_fmt = src_opaque ? zGUID_WICPixelFormat32bppRGBA : zGUID_WICPixelFormat32bppPRGBA;
                if (SUCCEEDED(zIWICBitmapSourceTransform_GetClosestPixelFormat(xform, &dst_fmt))) {
                    DstKind kind = classify_dst_fmt(&dst_fmt, src_opaque);
                    size_t bpp = dst_bpp(kind);
                    if (bpp != 0) {
                        size_t raw_stride = ((size_t)tw * bpp + 3u) & ~(size_t)3u;
                        size_t dst_bytes = (size_t)tw * (size_t)th * 4u;
                        size_t raw_bytes = raw_stride * (size_t)th;
                        if (raw_stride <= (size_t)tw * 4u && raw_bytes <= dst_bytes && raw_bytes <= 0xffffffffu) {
                            unsigned char *px = (unsigned char *)malloc(dst_bytes);
                            if (!px) { rc = -2; goto done; }
                            if (SUCCEEDED(zIWICBitmapSourceTransform_CopyPixels(
                                    xform, NULL, tw, th, &dst_fmt, WICBitmapTransformRotate0,
                                    (UINT)raw_stride, (UINT)raw_bytes, px))) {
                                convert_inplace_to_rgba(px, tw, th, raw_stride, kind);
                                *out = px;
                                *w = (int)tw;
                                *h = (int)th;
                                if (orig_w) *orig_w = (int)fw;
                                if (orig_h) *orig_h = (int)fh;
                                rc = 0;
                                goto done;
                            }
                            free(px);
                        }
                    }
                }
            }
        }
    }

    if (require_scaled) goto done;

    size_t stride = (size_t)fw * 4, n = stride * fh;
    unsigned char *px = (unsigned char *)malloc(n);
    if (!px) { rc = -2; goto done; }
    if (ff && is_tiff) {
        size_t elem_sz = ff->is_half ? sizeof(uint16_t) : sizeof(float);
        size_t row_stride = (size_t)fw * (size_t)ff->channels * elem_sz;
        unsigned char *row = (unsigned char *)malloc(row_stride);
        if (!row) { free(px); rc = -2; goto done; }
        for (UINT y = 0; y < fh; y++) {
            WICRect rect = {0, (INT)y, (INT)fw, 1};
            if (FAILED(IWICBitmapFrameDecode_CopyPixels(fr, &rect, (UINT)row_stride, (UINT)row_stride, row))) {
                free(row); free(px); goto done;
            }
            unsigned char *dst = px + (size_t)y * stride;
            for (UINT x = 0; x < fw; x++) {
                float r, g, b, a = 1.0f;
                size_t base = (size_t)x * (size_t)ff->channels;
                if (ff->is_half) {
                    const uint16_t *hp = (const uint16_t *)row + base;
                    r = half_to_float(hp[0]);
                    g = half_to_float(hp[1]);
                    b = half_to_float(hp[2]);
                    if (ff->has_alpha) a = half_to_float(hp[3]);
                } else {
                    const float *fp = (const float *)row + base;
                    r = fp[0];
                    g = fp[1];
                    b = fp[2];
                    if (ff->has_alpha) a = fp[3];
                }
                if (ff->premultiplied && a > 0.0f) {
                    r /= a; g /= a; b /= a;
                }
                dst[(size_t)x * 4 + 0] = float_to_u8(r);
                dst[(size_t)x * 4 + 1] = float_to_u8(g);
                dst[(size_t)x * 4 + 2] = float_to_u8(b);
                dst[(size_t)x * 4 + 3] = ff->has_alpha ? float_to_u8(a) : 255;
            }
        }
        free(row);
    } else if (ff && is_heif && hdr_rows && ff->is_half && ff->channels == 4 && ff->has_alpha && !ff->premultiplied) {
        /* A fasce, fino a 16 MB l'una: una foto intera in half peserebbe il doppio
         * dell'uscita, e una richiesta per riga potrebbe ridecodificare ogni volta. */
        size_t row_bytes = (size_t)fw * 8u;
        size_t rows = (16u << 20) / row_bytes;
        if (rows < 1) rows = 1;
        if (rows > fh) rows = fh;
        uint16_t *band = (uint16_t *)malloc(rows * row_bytes);
        if (!band) { free(px); rc = -2; goto done; }
        for (size_t y = 0; y < fh; y += rows) {
            size_t k = fh - y < rows ? fh - y : rows;
            WICRect rect = {0, (INT)y, (INT)fw, (INT)k};
            if (FAILED(IWICBitmapFrameDecode_CopyPixels(fr, &rect, (UINT)row_bytes, (UINT)(k * row_bytes), (BYTE *)band))) {
                free(band); free(px); goto done;
            }
            hdr_rows(hdr_ctx, band, px + y * stride, k * fw);
        }
        free(band);
    } else {
        if (FAILED(IWICImagingFactory_CreateFormatConverter(fac, &cv))) { free(px); goto done; }
        if (FAILED(IWICFormatConverter_Initialize(cv, (IWICBitmapSource *)fr, &zGUID_WICPixelFormat32bppRGBA,
                                                  WICBitmapDitherTypeNone, NULL, 0.0, WICBitmapPaletteTypeCustom))) {
            free(px); goto done;
        }
        if (FAILED(IWICFormatConverter_CopyPixels(cv, NULL, (UINT)stride, (UINT)n, px))) { free(px); goto done; }
    }
    *out = px;
    *w = (int)fw;
    *h = (int)fh;
    if (orig_w) *orig_w = (int)fw;
    if (orig_h) *orig_h = (int)fh;
    rc = 0;
done:
    if (cv) IWICFormatConverter_Release(cv);
    if (xform) zIWICBitmapSourceTransform_Release(xform);
    if (fr) IWICBitmapFrameDecode_Release(fr);
    if (dec) IWICBitmapDecoder_Release(dec);
    if (st) IWICStream_Release(st);
    if (fac) IWICImagingFactory_Release(fac);
    if (uninit) CoUninitialize();
    return rc;
}
