/* Windows Imaging Component: il codec immagine DI SISTEMA di Windows, il ripiego
 * per i formati che stb_image/libwebp/nanosvg non coprono (TIFF, ICO particolari,
 * JPEG XR, DDS e, se le estensioni sono installate, HEIC/AVIF) — lo stesso ruolo
 * di ImageMagick su Linux e di ImageIO su macOS. Compilato solo per Windows.
 *
 * Pixel in uscita: RGBA 8 bit NON premoltiplicati, malloc (zuer_img_free).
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
static const GUID zGUID_WICPixelFormat32bppRGBA = {0xf5c7ad2d, 0x6a8d, 0x43dd, {0xa7, 0xa8, 0xa2, 0x99, 0x35, 0x26, 0x1a, 0xe9}};

/* Formati float/half di WIC:
 * - per i contenitori HEIF/AVIF (`is_heif`), un frame float è scRGB lineare e
 *   `IWICFormatConverter` verso 32bppRGBA produce sRGB (`already_srgb = 1`,
 *   evitando doppia conversione in `toSrgb`, #23);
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

int zuer_wic_rgba(const uint8_t *data, size_t len, int max_pixels, int is_heif, int is_tiff, unsigned char **out, int *w, int *h, int *already_srgb) {
    *out = NULL;
    if (already_srgb) *already_srgb = 0;
    if (len == 0 || len > 0x7fffffff) return -1;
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
    const FloatFmt *ff = SUCCEEDED(IWICBitmapFrameDecode_GetPixelFormat(fr, &src_fmt)) ? find_float_fmt(&src_fmt) : NULL;
    if (ff && is_heif) {
        if (already_srgb) *already_srgb = 1;
    }
    UINT fw = 0, fh = 0;
    if (FAILED(IWICBitmapFrameDecode_GetSize(fr, &fw, &fh)) || fw == 0 || fh == 0) goto done;
    if ((int64_t)fw * fh > max_pixels) { rc = -3; goto done; }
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
    } else {
        if (FAILED(IWICImagingFactory_CreateFormatConverter(fac, &cv))) { free(px); goto done; }
        if (FAILED(IWICFormatConverter_Initialize(cv, (IWICBitmapSource *)fr, &zGUID_WICPixelFormat32bppRGBA,
                                                  WICBitmapDitherTypeNone, NULL, 0.0, WICBitmapPaletteTypeCustom))) {
            free(px); goto done;
        }
        if (FAILED(IWICFormatConverter_CopyPixels(cv, NULL, (UINT)stride, (UINT)n, px))) { free(px); goto done; }
    }
    *out = px; *w = (int)fw; *h = (int)fh;
    rc = 0;
done:
    if (cv) IWICFormatConverter_Release(cv);
    if (fr) IWICBitmapFrameDecode_Release(fr);
    if (dec) IWICBitmapDecoder_Release(dec);
    if (st) IWICStream_Release(st);
    if (fac) IWICImagingFactory_Release(fac);
    if (uninit) CoUninitialize();
    return rc;
}
