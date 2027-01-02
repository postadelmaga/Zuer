//! SDK leggero per i plugin decoder (`libdecoder_*.so` / `decoder_*.dll`).
//!
//! Espone esclusivamente il contratto ABI, i tipi di risultato, il rilevamento
//! formato, i frammenti canonici (`DocTarget`), le primitive cache su disco,
//! i processi esterni e le letture file grezze — senza trascinare dentro ogni
//! libreria dinamica il registro host, `meshcache`, `extract_cache`, lo
//! scheduler né gli estrattori ZIP/TAR dell'host.

const std = @import("std");
pub const abi = @import("decoder_abi.zig");
pub const i18n_core = abi.i18n_core;
pub const detect = @import("detect.zig");
pub const formats = @import("formats.zig");
pub const diskcache = @import("diskcache.zig");
pub const proc = @import("proc.zig");
pub const text_sanitize = @import("text_sanitize.zig");
const pathfrag = @import("fragment.zig");
const rawfile = @import("rawfile.zig");

pub const CsvData = abi.CsvData;
pub const Sheet = abi.Sheet;
pub const WorkbookData = abi.WorkbookData;
pub const MarkdownData = abi.MarkdownData;
pub const Face = abi.Face;
pub const SubMesh = abi.SubMesh;
pub const freeSubmeshTextures = abi.freeSubmeshTextures;
pub const MeshData = abi.MeshData;
pub const ImageData = abi.ImageData;
pub const Decoded = abi.Decoded;
pub const SliceC = abi.SliceC;
pub const RowC = abi.RowC;
pub const CsvDataC = abi.CsvDataC;
pub const SheetC = abi.SheetC;
pub const WorkbookDataC = abi.WorkbookDataC;
pub const MarkdownDataC = abi.MarkdownDataC;
pub const SubMeshC = abi.SubMeshC;
pub const MeshDataC = abi.MeshDataC;
pub const ImageDataC = abi.ImageDataC;
pub const DecodedTag = abi.DecodedTag;
pub const DecodedC = abi.DecodedC;
pub const pluginError = abi.pluginError;
pub const tr = i18n_core.tr;
pub const allocTr = i18n_core.allocTr;
pub const allocTrN = i18n_core.allocTrN;
pub const printTr = i18n_core.printTr;
pub const abi_contract = abi.abi_contract;
pub const abi_version = abi.abi_version;
pub const plugin_abi = abi.plugin_abi;
pub const HostServices = abi.HostServices;
pub const ParallelBody = abi.ParallelBody;
pub const SetHostFn = abi.SetHostFn;
pub const AbiVersionFn = abi.AbiVersionFn;
pub const DecodeFn = abi.DecodeFn;
pub const ExtensionsFn = abi.ExtensionsFn;
pub const ContentPrefixFn = abi.ContentPrefixFn;
pub const ReleaseCacheFn = abi.ReleaseCacheFn;
pub const PdfSearchRect = abi.PdfSearchRect;
pub const PdfSearchOutcome = abi.PdfSearchOutcome;
pub const PdfSearchResultC = abi.PdfSearchResultC;
pub const PdfSearchPageFn = abi.PdfSearchPageFn;
pub const PluginRequest = abi.PluginRequest;
pub const exportPlugin = abi.exportPlugin;
pub const LinkedPlugin = abi.LinkedPlugin;
pub const linkedPlugin = abi.linkedPlugin;
pub const expectNoLeakOnAllocFailure = abi.expectNoLeakOnAllocFailure;

pub const RunResult = proc.RunResult;
pub const default_run_timeout_ms = proc.default_run_timeout_ms;
pub const default_capture_capacity = proc.default_capture_capacity;
pub const max_capture_bytes = proc.max_capture_bytes;
pub const runCapture = proc.runCapture;
pub const runCaptureTimeout = proc.runCaptureTimeout;
pub const runCaptureCancel = proc.runCaptureCancel;
pub const runCaptureCapacity = proc.runCaptureCapacity;
pub const runDetached = proc.runDetached;

pub const Selection = pathfrag.Selection;
pub const DocTarget = pathfrag.DocTarget;
pub const isArchiveExt = pathfrag.isArchiveExt;
pub const fragmentIndex = pathfrag.index;
pub const stripFragment = pathfrag.strip;
pub const getExtension = pathfrag.extension;

pub fn finiteOrZero(x: f32) f32 {
    return if (std.math.isFinite(x)) x else 0;
}

pub fn readFileLibc(allocator: std.mem.Allocator, path: []const u8, max_bytes: usize) ![]u8 {
    return rawfile.readFile(allocator, path, max_bytes);
}

pub fn readFileTailLibc(allocator: std.mem.Allocator, path: []const u8, n: usize) ![]u8 {
    return rawfile.readFileTail(allocator, path, n);
}

pub fn fileSizeLibc(allocator: std.mem.Allocator, path: []const u8) ?u64 {
    return rawfile.fileSize(allocator, path) catch null;
}
