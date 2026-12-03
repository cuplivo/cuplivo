/// The product's name, in one place.
///
/// Window titles, the tray tooltip, the Linux autostart entry, notification
/// identity and outbound User-Agents all read it. They used to spell `'Kelivo'`
/// in their own literals, which is how six window titles survived a whole
/// re-brand; `tool/identity/verify.py`'s brand check exists to keep a literal
/// from coming back, and this constant is what it points at instead.
const String kAppName = 'Cuplivo';
