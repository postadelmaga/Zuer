//! Chiavi pubbliche Ed25519 per la verifica del manifest di aggiornamento (#90).
//!
//! Segnaposto (tutti zeri): spegne l'aggiornamento automatico nel binario e fa
//! fallire una release reale (`release.yml`) finché non viene sostituito con la
//! chiave pubblica generata da `scripts/update-keygen.sh`.
//!
//! Formato: 64 caratteri esadecimali minuscoli (32 byte grezzi Ed25519).
//! `backup_hex` è la chiave pubblica di riserva per la rotazione: la firma del
//! manifest è valida se verificata con `active_hex` oppure con `backup_hex`
//! (tutti zeri = nessuna chiave di riserva configurata).

pub const active_hex: []const u8 = "0000000000000000000000000000000000000000000000000000000000000000";
pub const backup_hex: []const u8 = "0000000000000000000000000000000000000000000000000000000000000000";
