//! Chiavi pubbliche Ed25519 per la verifica del manifest di aggiornamento (#90).
//!
//! Le private stanno fuori dal repository: l'attiva nel segreto GitHub
//! `UPDATER_SIGNING_KEY` (environment `release-signing`), la riserva offline. Rotazione:
//! docs/development.md. Con entrambe a zero l'aggiornamento automatico è spento e una
//! release reale fallisce (`release.yml`).
//!
//! Formato: 64 caratteri esadecimali minuscoli (32 byte grezzi Ed25519).
//! `backup_hex` è la chiave pubblica di riserva per la rotazione: la firma del
//! manifest è valida se verificata con `active_hex` oppure con `backup_hex`
//! (tutti zeri = nessuna chiave di riserva configurata).

pub const active_hex: []const u8 = "be674da9543a7c8a2274fa8b3bdc614eab7547e379ed2e24cfea29058a46f1ac";
pub const backup_hex: []const u8 = "4e3361f0103acbbd2ea290a5d808eb64fea3b0db31ba62286d61e5b6e155c39c";
