// A small C surface over FreeRDP's client library, so Swift never touches FreeRDP's own headers.
// One ErgoRDPSession is one remote desktop connection, run on its own thread.
#ifndef ERGORDP_FREERDP_BRIDGE_H
#define ERGORDP_FREERDP_BRIDGE_H

#include <stdbool.h>
#include <stdint.h>

typedef struct ErgoRDPSession ErgoRDPSession;

typedef enum {
    ErgoRDPCertificateReject = 0,
    ErgoRDPCertificateTrust = 1,     // accept and remember
    ErgoRDPCertificateTrustOnce = 2, // accept for this session only
} ErgoRDPCertificateDecision;

typedef struct {
    const char* host;
    int port;
    const char* commonName;
    const char* subject;
    const char* issuer;
    const char* fingerprint;
    /// Set when the server was seen before with a different certificate.
    bool changed;
    const char* previousFingerprint;
} ErgoRDPCertificate;

/// How the remote session wants the mouse pointer to look.
typedef enum {
    ErgoRDPPointerDefault = 0,
    ErgoRDPPointerHidden = 1,
    ErgoRDPPointerImage = 2,
} ErgoRDPPointerKind;

/// All callbacks arrive on the session's own thread, never the main thread.
typedef struct {
    void* user;
    /// The remote screen has this size and is drawn into `surface`, an IOSurfaceRef (BGRA, opaque).
    /// Sent before `connected`, and again whenever the remote desktop is resized. Retain the
    /// surface to keep using it after the callback returns.
    void (*screen)(void* user, void* surface, int width, int height);
    /// The server accepted the sign-in.
    void (*connected)(void* user);
    /// Part of the surface changed.
    void (*painted)(void* user);
    /// The pointer shape changed. For ErgoRDPPointerImage, `pixels` is width*height BGRA.
    void (*pointer)(void* user, ErgoRDPPointerKind kind, const uint8_t* pixels, int width, int height, int hotX, int hotY);
    /// The server presented a certificate that needs a decision.
    ErgoRDPCertificateDecision (*certificate)(void* user, const ErgoRDPCertificate* certificate);
    /// The server wants credentials that were not supplied. Fill the buffers (each `capacity`
    /// bytes, NUL terminated) and return true, or return false to give up.
    bool (*credentials)(void* user, bool forGateway, char* userName, char* domain, char* password, int capacity);
    /// The remote clipboard now holds this text (UTF-8).
    void (*remoteClipboard)(void* user, const char* text);
    /// Always the last callback. `errorName` is FreeRDP's identifier (for example
    /// "ERRCONNECT_LOGON_FAILURE"), empty when nothing went wrong.
    void (*ended)(void* user, bool wasConnected, const char* errorName, const char* errorText);
} ErgoRDPCallbacks;

/// Starts a session. `arguments` are FreeRDP command-line options ("/v:host", "/u:user", ...),
/// without a program name. Returns NULL if the session could not be created; otherwise `ended`
/// is guaranteed to be called exactly once.
ErgoRDPSession* ergordp_session_start(const char* const* arguments, int count, const ErgoRDPCallbacks* callbacks);

/// Asks the session to disconnect. `ended` follows.
void ergordp_session_stop(ErgoRDPSession* session);

/// Frees the session. Call once, after `ended`.
void ergordp_session_release(ErgoRDPSession* session);

/// `button`: 0 none (move only), 1 left, 2 right, 3 middle.
void ergordp_session_mouse(ErgoRDPSession* session, int x, int y, int button, bool down);
/// `delta` is in wheel notches times 120, positive away from the user (or to the right).
void ergordp_session_wheel(ErgoRDPSession* session, int x, int y, int delta, bool horizontal);
/// `macKeyCode` is the hardware key code from NSEvent.
void ergordp_session_key(ErgoRDPSession* session, uint16_t macKeyCode, bool down, bool repeat);
/// Presses and releases Ctrl+Alt+Delete on the remote machine.
void ergordp_session_ctrl_alt_del(ErgoRDPSession* session);
/// Asks the remote desktop to change size. Returns false if the server does not support it (yet).
bool ergordp_session_resize(ErgoRDPSession* session, int width, int height, int scalePercent);
/// Tells the remote machine what text the local clipboard holds (UTF-8), or NULL for none.
void ergordp_session_set_local_clipboard(ErgoRDPSession* session, const char* text);

#endif
