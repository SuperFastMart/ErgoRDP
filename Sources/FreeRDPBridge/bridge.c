// One remote desktop session on top of FreeRDP's client library.
//
// Threads: the session runs on its own thread (connect, then FreeRDP's event loop). The app calls
// in from the main thread to send input, resize, or stop. `lock` guards what both sides touch.

#include "FreeRDPBridge.h"
#include "surface.h"

#include <pthread.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>

#include <freerdp/freerdp.h>
#include <freerdp/client.h>
#include <freerdp/client/channels.h>
#include <freerdp/client/cliprdr.h>
#include <freerdp/client/client_cliprdr_file.h>
#include <freerdp/client/cmdline.h>
#include <freerdp/client/disp.h>
#include <freerdp/channels/channels.h>
#include <freerdp/channels/cliprdr.h>
#include <freerdp/channels/disp.h>
#include <freerdp/codec/color.h>
#include <freerdp/error.h>
#include <freerdp/utils/cliprdr_utils.h>
#include <winpr/clipboard.h>
#include <winpr/synch.h>
#include <freerdp/gdi/gdi.h>
#include <freerdp/graphics.h>
#include <freerdp/input.h>
#include <freerdp/settings.h>
#include <winpr/input.h>
#include <winpr/string.h>
#include <winpr/synch.h>
#include <winpr/user.h>
#include <winpr/wlog.h>

#define CREDENTIAL_CAPACITY 512

// Clears memory that held a secret, in a way the compiler may not optimise away.
static void wipe(void* memory, size_t size) {
    volatile unsigned char* bytes = memory;
    while (size--) *bytes++ = 0;
}

struct ErgoRDPSession {
    ErgoRDPCallbacks callbacks;
    rdpContext* context;
    pthread_t thread;
    bool threadStarted;

    int argc;
    char** argv;

    // Written only on the session thread.
    void* surface; // IOSurfaceRef, see surface.h
    int width;
    int height;

    pthread_mutex_t lock;
    // Guarded by `lock`.
    bool active;                  // connected, so input and channel calls are allowed
    DispClientContext* display;   // resize channel, once the server has offered it
    bool displayReady;
    CliprdrClientContext* clipboard;
    char* localClipboard;         // UTF-8 text the local clipboard holds, or NULL
    char* localFiles;             // the files it holds, as a text/uri-list, or NULL
    UINT32 serverFileFormat;      // the server's id for its file list, 0 when it offers no files
    UINT32 awaited[8];            // formats asked of the server whose answers are still to come
    int awaitedCount;
    BYTE* remoteFileList;         // the server's file list as it sent it
    size_t remoteFileListSize;
    BYTE* heldFileList;           // main thread only: the list FreeRDP's helper is reading
    bool filesClosing;

    // File copy and paste. All NULL/0 unless the session was started with it switched on.
    // FreeRDP's helper does the transfers; `fileLock` keeps the main thread out of it while the
    // channel is being torn down, and `clipLock` serialises the short calls into it.
    CliprdrFileContext* file;
    bool fileAttached;            // the helper is attached to the clipboard channel
    wClipboard* converter;        // turns a list of local paths into Windows file descriptors
    UINT32 localFileFormat;       // our id for "FileGroupDescriptorW"
    HANDLE fileListArrived;
    pthread_mutex_t fileLock;
    pthread_mutex_t clipLock;
};

typedef struct {
    rdpClientContext common;
    ErgoRDPSession* session;
} BridgeContext;

typedef struct {
    rdpPointer pointer;
    uint8_t* pixels; // BGRA, pointer.width * pointer.height
} BridgePointer;

static ErgoRDPSession* session_of(rdpContext* context) {
    return ((BridgeContext*)context)->session;
}

// MARK: - Screen

static void make_surface(ErgoRDPSession* session, int width, int height) {
    bridge_surface_release(session->surface);
    session->surface = bridge_surface_create(width, height);
    session->width = width;
    session->height = height;
    if (session->surface) {
        session->callbacks.screen(session->callbacks.user, session->surface, width, height);
    }
}

static BOOL begin_paint(rdpContext* context) {
    context->gdi->primary->hdc->hwnd->invalid->null = TRUE;
    return TRUE;
}

// Copies the part of FreeRDP's frame buffer that just changed into the surface the app displays.
static BOOL end_paint(rdpContext* context) {
    ErgoRDPSession* session = session_of(context);
    rdpGdi* gdi = context->gdi;
    HGDI_WND window = gdi->primary->hdc->hwnd;
    HGDI_RGN invalid = window->invalid;
    if (invalid->null) return TRUE;

    int x = invalid->x, y = invalid->y, w = invalid->w, h = invalid->h;
    if (x < 0) { w += x; x = 0; }
    if (y < 0) { h += y; y = 0; }
    if (x + w > session->width) w = session->width - x;
    if (y + h > session->height) h = session->height - y;
    if (x + w > gdi->width) w = gdi->width - x;
    if (y + h > gdi->height) h = gdi->height - y;

    if (session->surface && w > 0 && h > 0) {
        size_t rowBytes = 0;
        uint8_t* base = bridge_surface_lock(session->surface, &rowBytes);
        for (int row = 0; row < h; row++) {
            const uint32_t* source = (const uint32_t*)(gdi->primary_buffer + (size_t)(y + row) * gdi->stride) + x;
            uint32_t* target = (uint32_t*)(base + (size_t)(y + row) * rowBytes) + x;
            // FreeRDP leaves the fourth byte undefined; the surface must be opaque.
            for (int column = 0; column < w; column++) target[column] = source[column] | 0xFF000000u;
        }
        bridge_surface_unlock(session->surface);
        session->callbacks.painted(session->callbacks.user);
    }

    invalid->null = TRUE;
    window->ninvalid = 0;
    return TRUE;
}

static BOOL desktop_resize(rdpContext* context) {
    ErgoRDPSession* session = session_of(context);
    rdpSettings* settings = context->settings;
    UINT32 width = freerdp_settings_get_uint32(settings, FreeRDP_DesktopWidth);
    UINT32 height = freerdp_settings_get_uint32(settings, FreeRDP_DesktopHeight);
    if (!gdi_resize(context->gdi, width, height)) return FALSE;
    make_surface(session, (int)width, (int)height);
    return session->surface != NULL;
}

// MARK: - Pointer

static BOOL pointer_new(rdpContext* context, rdpPointer* pointer) {
    BridgePointer* mine = (BridgePointer*)pointer;
    size_t size = (size_t)pointer->width * pointer->height * 4;
    if (size == 0) return FALSE;
    mine->pixels = calloc(1, size);
    if (!mine->pixels) return FALSE;
    if (!freerdp_image_copy_from_pointer_data(mine->pixels, PIXEL_FORMAT_BGRA32, pointer->width * 4, 0, 0,
                                              pointer->width, pointer->height, pointer->xorMaskData,
                                              pointer->lengthXorMask, pointer->andMaskData,
                                              pointer->lengthAndMask, pointer->xorBpp, &context->gdi->palette)) {
        free(mine->pixels);
        mine->pixels = NULL;
        return FALSE;
    }
    return TRUE;
}

static void pointer_free(rdpContext* context, rdpPointer* pointer) {
    (void)context;
    BridgePointer* mine = (BridgePointer*)pointer;
    free(mine->pixels);
    mine->pixels = NULL;
}

static BOOL pointer_set(rdpContext* context, rdpPointer* pointer) {
    ErgoRDPSession* session = session_of(context);
    BridgePointer* mine = (BridgePointer*)pointer;
    if (mine->pixels) {
        session->callbacks.pointer(session->callbacks.user, ErgoRDPPointerImage, mine->pixels, (int)pointer->width,
                                   (int)pointer->height, (int)pointer->xPos, (int)pointer->yPos);
    }
    return TRUE;
}

static BOOL pointer_set_null(rdpContext* context) {
    ErgoRDPSession* session = session_of(context);
    session->callbacks.pointer(session->callbacks.user, ErgoRDPPointerHidden, NULL, 0, 0, 0, 0);
    return TRUE;
}

static BOOL pointer_set_default(rdpContext* context) {
    ErgoRDPSession* session = session_of(context);
    session->callbacks.pointer(session->callbacks.user, ErgoRDPPointerDefault, NULL, 0, 0, 0, 0);
    return TRUE;
}

static BOOL pointer_set_position(rdpContext* context, UINT32 x, UINT32 y) {
    (void)context; (void)x; (void)y;
    return TRUE;
}

// MARK: - Clipboard (text, and files when switched on)

static const char* const kFileListFormat = "FileGroupDescriptorW";

// With file copy and paste on, FreeRDP's helper keeps the channel's `custom` pointer for
// itself, so the session is found through this small table instead.
static pthread_mutex_t clipboardOwnersLock = PTHREAD_MUTEX_INITIALIZER;
static struct { CliprdrClientContext* clipboard; ErgoRDPSession* session; } clipboardOwners[256];

static void clipboard_owner_set(CliprdrClientContext* clipboard, ErgoRDPSession* session) {
    pthread_mutex_lock(&clipboardOwnersLock);
    size_t free_slot = SIZE_MAX;
    for (size_t i = 0; i < ARRAYSIZE(clipboardOwners); i++) {
        if (clipboardOwners[i].clipboard == clipboard) { free_slot = i; break; }
        if (!clipboardOwners[i].clipboard && free_slot == SIZE_MAX) free_slot = i;
    }
    if (free_slot != SIZE_MAX) {
        clipboardOwners[free_slot].clipboard = session ? clipboard : NULL;
        clipboardOwners[free_slot].session = session;
    }
    pthread_mutex_unlock(&clipboardOwnersLock);
}

static ErgoRDPSession* clipboard_owner(CliprdrClientContext* clipboard) {
    ErgoRDPSession* session = NULL;
    pthread_mutex_lock(&clipboardOwnersLock);
    for (size_t i = 0; i < ARRAYSIZE(clipboardOwners); i++) {
        if (clipboardOwners[i].clipboard == clipboard) { session = clipboardOwners[i].session; break; }
    }
    pthread_mutex_unlock(&clipboardOwnersLock);
    return session;
}

// Asks the server for the data in one of its formats, remembering which, because the answer
// does not say.
static UINT clipboard_request(ErgoRDPSession* session, CliprdrClientContext* clipboard, UINT32 format) {
    pthread_mutex_lock(&session->lock);
    if (session->awaitedCount < (int)ARRAYSIZE(session->awaited)) session->awaited[session->awaitedCount++] = format;
    pthread_mutex_unlock(&session->lock);
    CLIPRDR_FORMAT_DATA_REQUEST request = { 0 };
    request.common.msgType = CB_FORMAT_DATA_REQUEST;
    request.common.dataLen = 4;
    request.requestedFormatId = format;
    return clipboard->ClientFormatDataRequest(clipboard, &request);
}

// Tells the server which formats the local clipboard can supply: text, files, both or nothing.
static UINT clipboard_announce(ErgoRDPSession* session, CliprdrClientContext* clipboard, bool hasText, bool hasFiles) {
    CLIPRDR_FORMAT formats[2] = { 0 };
    UINT32 count = 0;
    if (hasText) formats[count++].formatId = CF_UNICODETEXT;
    if (session->fileAttached) {
        if (hasFiles) {
            formats[count].formatId = session->localFileFormat;
            formats[count++].formatName = (char*)kFileListFormat;
        }
        // The local clipboard changed, so whatever either side offered before is void.
        pthread_mutex_lock(&session->clipLock);
        (void)cliprdr_file_context_clear(session->file);
        (void)cliprdr_file_context_notify_new_client_format_list(session->file);
        pthread_mutex_unlock(&session->clipLock);
    }
    CLIPRDR_FORMAT_LIST list = { 0 };
    list.common.msgType = CB_FORMAT_LIST;
    list.numFormats = count;
    list.formats = count ? formats : NULL;
    return clipboard->ClientFormatList(clipboard, &list);
}

static UINT clipboard_monitor_ready(CliprdrClientContext* clipboard, const CLIPRDR_MONITOR_READY* ready) {
    (void)ready;
    ErgoRDPSession* session = clipboard_owner(clipboard);
    if (!session) return CHANNEL_RC_OK;

    CLIPRDR_GENERAL_CAPABILITY_SET general = { 0 };
    general.capabilitySetType = CB_CAPSTYPE_GENERAL;
    general.capabilitySetLength = CB_CAPSTYPE_GENERAL_LEN;
    general.version = CB_CAPS_VERSION_2;
    general.generalFlags = CB_USE_LONG_FORMAT_NAMES;
    // Files are only offered when the server said it can stream them.
    if (session->fileAttached) general.generalFlags |= cliprdr_file_context_current_flags(session->file);
    CLIPRDR_CAPABILITIES capabilities = { 0 };
    capabilities.cCapabilitiesSets = 1;
    capabilities.capabilitySets = (CLIPRDR_CAPABILITY_SET*)&general;
    UINT status = clipboard->ClientCapabilities(clipboard, &capabilities);
    if (status != CHANNEL_RC_OK) return status;

    pthread_mutex_lock(&session->lock);
    bool hasText = session->localClipboard != NULL;
    bool hasFiles = session->localFiles != NULL;
    pthread_mutex_unlock(&session->lock);
    return clipboard_announce(session, clipboard, hasText, hasFiles);
}

static UINT clipboard_server_capabilities(CliprdrClientContext* clipboard, const CLIPRDR_CAPABILITIES* capabilities) {
    ErgoRDPSession* session = clipboard_owner(clipboard);
    if (!session || !session->fileAttached) return CHANNEL_RC_OK;

    UINT32 flags = 0;
    const BYTE* next = (const BYTE*)capabilities->capabilitySets;
    for (UINT32 i = 0; next && i < capabilities->cCapabilitiesSets; i++) {
        const CLIPRDR_CAPABILITY_SET* set = (const CLIPRDR_CAPABILITY_SET*)next;
        if (set->capabilitySetType == CB_CAPSTYPE_GENERAL) {
            flags = ((const CLIPRDR_GENERAL_CAPABILITY_SET*)set)->generalFlags;
        }
        if (set->capabilitySetLength == 0) break;
        next += set->capabilitySetLength;
    }
    (void)cliprdr_file_context_remote_set_flags(session->file, flags);
    return CHANNEL_RC_OK;
}

// The remote clipboard changed. If it holds files, tell the app; otherwise ask for its text.
static UINT clipboard_server_format_list(CliprdrClientContext* clipboard, const CLIPRDR_FORMAT_LIST* list) {
    ErgoRDPSession* session = clipboard_owner(clipboard);
    if (!session) return CHANNEL_RC_OK;

    bool hasText = false;
    UINT32 fileFormat = 0;
    for (UINT32 i = 0; i < list->numFormats; i++) {
        const CLIPRDR_FORMAT* format = &list->formats[i];
        if (format->formatId == CF_UNICODETEXT) hasText = true;
        if (format->formatName && strcmp(format->formatName, kFileListFormat) == 0) fileFormat = format->formatId;
    }
    if (session->fileAttached) {
        pthread_mutex_lock(&session->clipLock);
        (void)cliprdr_file_context_clear(session->file);
        (void)cliprdr_file_context_notify_new_server_format_list(session->file);
        pthread_mutex_unlock(&session->clipLock);
    } else {
        fileFormat = 0;
    }
    pthread_mutex_lock(&session->lock);
    session->serverFileFormat = fileFormat;
    pthread_mutex_unlock(&session->lock);

    CLIPRDR_FORMAT_LIST_RESPONSE response = { 0 };
    response.common.msgType = CB_FORMAT_LIST_RESPONSE;
    response.common.msgFlags = CB_RESPONSE_OK;
    UINT status = clipboard->ClientFormatListResponse(clipboard, &response);
    if (status != CHANNEL_RC_OK) return status;

    if (fileFormat != 0) {
        // The app fetches the list from the main thread: see ergordp_session_take_remote_files.
        if (session->callbacks.remoteFiles) session->callbacks.remoteFiles(session->callbacks.user);
        return CHANNEL_RC_OK;
    }
    return hasText ? clipboard_request(session, clipboard, CF_UNICODETEXT) : CHANNEL_RC_OK;
}

static UINT clipboard_server_format_list_response(CliprdrClientContext* clipboard,
                                                  const CLIPRDR_FORMAT_LIST_RESPONSE* response) {
    (void)clipboard; (void)response;
    return CHANNEL_RC_OK;
}

// Something asked of the server arrived: its text (UTF-16, handed to the app as UTF-8) or
// its list of copied files (kept for whoever is waiting in remote_file_list).
static UINT clipboard_server_format_data_response(CliprdrClientContext* clipboard,
                                                  const CLIPRDR_FORMAT_DATA_RESPONSE* response) {
    ErgoRDPSession* session = clipboard_owner(clipboard);
    if (!session) return CHANNEL_RC_OK;
    bool ok = response->common.msgFlags == CB_RESPONSE_OK && response->requestedFormatData;

    pthread_mutex_lock(&session->lock);
    UINT32 format = CF_UNICODETEXT;
    if (session->awaitedCount > 0) {
        format = session->awaited[0];
        session->awaitedCount--;
        memmove(&session->awaited[0], &session->awaited[1], (size_t)session->awaitedCount * sizeof(UINT32));
    }
    if (format != CF_UNICODETEXT) {
        free(session->remoteFileList);
        session->remoteFileList = NULL;
        session->remoteFileListSize = 0;
        if (ok && response->common.dataLen > 0) {
            session->remoteFileList = malloc(response->common.dataLen);
            if (session->remoteFileList) {
                memcpy(session->remoteFileList, response->requestedFormatData, response->common.dataLen);
                session->remoteFileListSize = response->common.dataLen;
            }
        }
    }
    pthread_mutex_unlock(&session->lock);

    if (format != CF_UNICODETEXT) {
        (void)SetEvent(session->fileListArrived);
        return CHANNEL_RC_OK;
    }
    if (!ok) return CHANNEL_RC_OK;
    size_t characters = response->common.dataLen / sizeof(WCHAR);
    char* text = ConvertWCharNToUtf8Alloc((const WCHAR*)response->requestedFormatData, characters, NULL);
    if (text) {
        session->callbacks.remoteClipboard(session->callbacks.user, text);
        free(text);
    }
    return CHANNEL_RC_OK;
}

// Turns a text/uri-list of local files into the file list Windows expects. Folders are
// walked, so the list also names everything inside them. Returns CHANNEL_RC_OK and a buffer
// to free(), or an error. `file` may be NULL when only the list is wanted.
static UINT file_list_from_uris(wClipboard* converter, CliprdrFileContext* file, UINT32 flags,
                                const char* uris, BYTE** data, UINT32* size, UINT32* count) {
    UINT32 length = (UINT32)strlen(uris);
    UINT32 descriptorBytes = 0;
    ClipboardLock(converter);
    bool ok = !file || cliprdr_file_context_update_client_data(file, uris, length);
    ok = ok && ClipboardSetData(converter, ClipboardGetFormatId(converter, "text/uri-list"), uris, length);
    FILEDESCRIPTORW* descriptors =
        ok ? ClipboardGetData(converter, ClipboardGetFormatId(converter, kFileListFormat), &descriptorBytes) : NULL;
    (void)ClipboardEmpty(converter);
    ClipboardUnlock(converter);
    if (!descriptors) return ERROR_INTERNAL_ERROR;

    UINT32 entries = descriptorBytes / (UINT32)sizeof(FILEDESCRIPTORW);
    UINT status = cliprdr_serialize_file_list_ex(flags, descriptors, entries, data, size);
    free(descriptors);
    if (status == CHANNEL_RC_OK && count) *count = entries;
    return status;
}

// The remote machine is pasting: send it the local text as UTF-16, or the list of local files.
// (The files' contents are then asked for piece by piece, which FreeRDP's helper answers.)
static UINT clipboard_server_format_data_request(CliprdrClientContext* clipboard,
                                                 const CLIPRDR_FORMAT_DATA_REQUEST* request) {
    ErgoRDPSession* session = clipboard_owner(clipboard);
    CLIPRDR_FORMAT_DATA_RESPONSE response = { 0 };
    response.common.msgType = CB_FORMAT_DATA_RESPONSE;
    response.common.msgFlags = CB_RESPONSE_FAIL;
    if (!session) return clipboard->ClientFormatDataResponse(clipboard, &response);

    WCHAR* wide = NULL;
    BYTE* fileList = NULL;
    if (request->requestedFormatId == CF_UNICODETEXT) {
        pthread_mutex_lock(&session->lock);
        char* text = session->localClipboard ? strdup(session->localClipboard) : NULL;
        pthread_mutex_unlock(&session->lock);
        if (text) {
            size_t characters = 0;
            wide = ConvertUtf8ToWCharAlloc(text, &characters);
            free(text);
            if (wide) {
                response.common.msgFlags = CB_RESPONSE_OK;
                response.common.dataLen = (UINT32)((characters + 1) * sizeof(WCHAR));
                response.requestedFormatData = (const BYTE*)wide;
            }
        }
    } else if (session->fileAttached && request->requestedFormatId == session->localFileFormat) {
        pthread_mutex_lock(&session->lock);
        char* uris = session->localFiles ? strdup(session->localFiles) : NULL;
        pthread_mutex_unlock(&session->lock);
        if (uris) {
            UINT32 size = 0;
            pthread_mutex_lock(&session->clipLock);
            UINT status = file_list_from_uris(session->converter, session->file,
                                              cliprdr_file_context_remote_get_flags(session->file),
                                              uris, &fileList, &size, NULL);
            pthread_mutex_unlock(&session->clipLock);
            free(uris);
            if (status == CHANNEL_RC_OK && fileList) {
                response.common.msgFlags = CB_RESPONSE_OK;
                response.common.dataLen = size;
                response.requestedFormatData = fileList;
            }
        }
    }
    UINT status = clipboard->ClientFormatDataResponse(clipboard, &response);
    free(wide);
    free(fileList);
    return status;
}

// Called by FreeRDP's helper, on the main thread, for the server's list of copied files.
// Asks the server and waits for the answer, which arrives on the channel's own thread.
static const void* remote_file_list(void* userdata, const char* mimeType, size_t* size) {
    ErgoRDPSession* session = userdata;
    if (size) *size = 0;
    if (!size || !mimeType || strcmp(mimeType, kFileListFormat) != 0) return NULL;

    // Reset before checking for a closing channel, so its wake-up cannot be lost.
    (void)ResetEvent(session->fileListArrived);
    pthread_mutex_lock(&session->lock);
    CliprdrClientContext* clipboard = (session->active && !session->filesClosing) ? session->clipboard : NULL;
    UINT32 format = session->serverFileFormat;
    free(session->remoteFileList);
    session->remoteFileList = NULL;
    session->remoteFileListSize = 0;
    pthread_mutex_unlock(&session->lock);
    if (!clipboard || format == 0) return NULL;

    if (clipboard_request(session, clipboard, format) != CHANNEL_RC_OK) return NULL;
    HANDLE events[2] = { session->fileListArrived, freerdp_abort_event(session->context) };
    // This holds up the main thread, so a server that never answers is given up on quickly.
    DWORD patience = freerdp_settings_get_uint32(session->context->settings, FreeRDP_TcpAckTimeout);
    if (patience > 3000) patience = 3000;
    (void)WaitForMultipleObjects(2, events, FALSE, patience);

    // Take the list out of the channel thread's reach: a late or repeated answer from the
    // server replaces `remoteFileList`, and must not free what the helper is still reading.
    pthread_mutex_lock(&session->lock);
    free(session->heldFileList);
    session->heldFileList = session->remoteFileList;
    *size = session->remoteFileListSize;
    session->remoteFileList = NULL;
    session->remoteFileListSize = 0;
    pthread_mutex_unlock(&session->lock);
    return session->heldFileList;   // stays valid until the next call or the end
}

// MARK: - Channels

static UINT display_caps(DispClientContext* display, UINT32 maxMonitors, UINT32 factorA, UINT32 factorB) {
    (void)maxMonitors; (void)factorA; (void)factorB;
    ErgoRDPSession* session = display->custom;
    pthread_mutex_lock(&session->lock);
    session->displayReady = true;
    pthread_mutex_unlock(&session->lock);
    return CHANNEL_RC_OK;
}

// Lets go anyone on the main thread waiting for an answer from the server, and stops new waits.
static void clipboard_closing(ErgoRDPSession* session) {
    pthread_mutex_lock(&session->lock);
    session->filesClosing = true;
    pthread_mutex_unlock(&session->lock);
    if (session->fileListArrived) (void)SetEvent(session->fileListArrived);
}

static void channel_connected(void* context, const ChannelConnectedEventArgs* event) {
    ErgoRDPSession* session = session_of(context);
    if (strcmp(event->name, DISP_DVC_CHANNEL_NAME) == 0) {
        DispClientContext* display = event->pInterface;
        display->custom = session;
        display->DisplayControlCaps = display_caps;
        pthread_mutex_lock(&session->lock);
        session->display = display;
        pthread_mutex_unlock(&session->lock);
    } else if (strcmp(event->name, CLIPRDR_SVC_CHANNEL_NAME) == 0) {
        CliprdrClientContext* clipboard = event->pInterface;
        clipboard_owner_set(clipboard, session);
        clipboard->custom = session;
        clipboard->MonitorReady = clipboard_monitor_ready;
        clipboard->ServerCapabilities = clipboard_server_capabilities;
        clipboard->ServerFormatList = clipboard_server_format_list;
        clipboard->ServerFormatListResponse = clipboard_server_format_list_response;
        clipboard->ServerFormatDataRequest = clipboard_server_format_data_request;
        clipboard->ServerFormatDataResponse = clipboard_server_format_data_response;
        // The helper adds its own handlers for the files' contents, and takes over `custom`.
        if (session->file) session->fileAttached = cliprdr_file_context_init(session->file, clipboard);
        pthread_mutex_lock(&session->lock);
        session->clipboard = clipboard;
        pthread_mutex_unlock(&session->lock);
    } else {
        // Graphics pipeline and the other standard channels.
        freerdp_client_OnChannelConnectedEventHandler(context, event);
    }
}

static void channel_disconnected(void* context, const ChannelDisconnectedEventArgs* event) {
    ErgoRDPSession* session = session_of(context);
    if (strcmp(event->name, DISP_DVC_CHANNEL_NAME) == 0) {
        pthread_mutex_lock(&session->lock);
        session->display = NULL;
        session->displayReady = false;
        pthread_mutex_unlock(&session->lock);
    } else if (strcmp(event->name, CLIPRDR_SVC_CHANNEL_NAME) == 0) {
        CliprdrClientContext* clipboard = event->pInterface;
        clipboard_closing(session);
        // The main thread makes its clipboard calls holding `fileLock`, so once this has it
        // none is in progress and, with `clipboard` cleared, none can start.
        pthread_mutex_lock(&session->fileLock);
        pthread_mutex_lock(&session->lock);
        session->clipboard = NULL;
        pthread_mutex_unlock(&session->lock);
        if (session->fileAttached) {
            (void)cliprdr_file_context_uninit(session->file, clipboard);
            session->fileAttached = false;
            clipboard->custom = NULL;
        }
        pthread_mutex_unlock(&session->fileLock);
        clipboard_owner_set(clipboard, NULL);
    } else {
        freerdp_client_OnChannelDisconnectedEventHandler(context, event);
    }
}

// MARK: - Connection callbacks

static BOOL pre_connect(freerdp* instance) {
    rdpContext* context = instance->context;
    freerdp_settings_set_uint32(context->settings, FreeRDP_OsMajorType, OSMAJORTYPE_MACINTOSH);
    freerdp_settings_set_uint32(context->settings, FreeRDP_OsMinorType, OSMINORTYPE_MACINTOSH);
    PubSub_SubscribeChannelConnected(context->pubSub, channel_connected);
    PubSub_SubscribeChannelDisconnected(context->pubSub, channel_disconnected);
    return TRUE;
}

static BOOL post_connect(freerdp* instance) {
    rdpContext* context = instance->context;
    ErgoRDPSession* session = session_of(context);
    if (!gdi_init(instance, PIXEL_FORMAT_BGRX32)) return FALSE;

    rdpPointer pointer = { 0 };
    pointer.size = sizeof(BridgePointer);
    pointer.New = pointer_new;
    pointer.Free = pointer_free;
    pointer.Set = pointer_set;
    pointer.SetNull = pointer_set_null;
    pointer.SetDefault = pointer_set_default;
    pointer.SetPosition = pointer_set_position;
    graphics_register_pointer(context->graphics, &pointer);

    context->update->BeginPaint = begin_paint;
    context->update->EndPaint = end_paint;
    context->update->DesktopResize = desktop_resize;

    make_surface(session, context->gdi->width, context->gdi->height);
    return session->surface != NULL;
}

static void post_disconnect(freerdp* instance) {
    rdpContext* context = instance->context;
    PubSub_UnsubscribeChannelConnected(context->pubSub, channel_connected);
    PubSub_UnsubscribeChannelDisconnected(context->pubSub, channel_disconnected);
    gdi_free(instance);
}

static DWORD ask_about_certificate(freerdp* instance, const char* host, UINT16 port, const char* commonName,
                                   const char* subject, const char* issuer, const char* fingerprint,
                                   const char* previousFingerprint, bool changed) {
    ErgoRDPSession* session = session_of(instance->context);
    ErgoRDPCertificate certificate = { 0 };
    certificate.host = host ? host : "";
    certificate.port = port;
    certificate.commonName = commonName ? commonName : "";
    certificate.subject = subject ? subject : "";
    certificate.issuer = issuer ? issuer : "";
    certificate.fingerprint = fingerprint ? fingerprint : "";
    certificate.changed = changed;
    certificate.previousFingerprint = previousFingerprint ? previousFingerprint : "";
    return (DWORD)session->callbacks.certificate(session->callbacks.user, &certificate);
}

static DWORD verify_certificate(freerdp* instance, const char* host, UINT16 port, const char* commonName,
                                const char* subject, const char* issuer, const char* fingerprint, DWORD flags) {
    (void)flags;
    return ask_about_certificate(instance, host, port, commonName, subject, issuer, fingerprint, NULL, false);
}

static DWORD verify_changed_certificate(freerdp* instance, const char* host, UINT16 port, const char* commonName,
                                        const char* subject, const char* issuer, const char* fingerprint,
                                        const char* oldSubject, const char* oldIssuer, const char* oldFingerprint,
                                        DWORD flags) {
    (void)oldSubject; (void)oldIssuer; (void)flags;
    return ask_about_certificate(instance, host, port, commonName, subject, issuer, fingerprint, oldFingerprint, true);
}

static void copy_into(char* buffer, const char* value) {
    buffer[0] = '\0';
    if (value) strlcpy(buffer, value, CREDENTIAL_CAPACITY);
}

static BOOL authenticate(freerdp* instance, char** username, char** password, char** domain, rdp_auth_reason reason) {
    ErgoRDPSession* session = session_of(instance->context);
    char user[CREDENTIAL_CAPACITY], dom[CREDENTIAL_CAPACITY], pass[CREDENTIAL_CAPACITY];
    copy_into(user, *username);
    copy_into(dom, *domain);
    copy_into(pass, NULL);
    bool forGateway = reason == GW_AUTH_HTTP || reason == GW_AUTH_RDG || reason == GW_AUTH_RPC;
    bool answered = session->callbacks.credentials(session->callbacks.user, forGateway, user, dom, pass, CREDENTIAL_CAPACITY);
    if (answered) {
        free(*username);
        free(*domain);
        free(*password);
        *username = strdup(user);
        *domain = strdup(dom);
        *password = strdup(pass);
    }
    wipe(pass, sizeof(pass));
    return answered ? TRUE : FALSE;
}

static BOOL client_new(freerdp* instance, rdpContext* context) {
    (void)context;
    instance->PreConnect = pre_connect;
    instance->PostConnect = post_connect;
    instance->PostDisconnect = post_disconnect;
    instance->VerifyCertificateEx = verify_certificate;
    instance->VerifyChangedCertificateEx = verify_changed_certificate;
    instance->AuthenticateEx = authenticate;
    return TRUE;
}

// MARK: - FreeRDP's log

// FreeRDP has one log for the whole process and does not say which session a line is about. The
// session whose thread is logging is kept here, so a line can be handed to the session it
// belongs to. Lines from FreeRDP's other threads belong to nobody and only go to standard error.
static _Thread_local ErgoRDPSession* loggingSession = NULL;

static BOOL log_message(const wLogMessage* message) {
    const char* text = message->TextString ? message->TextString : "";
    // Standard error still gets every line, as it did before the log was routed through here.
    fprintf(stderr, "%s%s\n", message->PrefixString ? message->PrefixString : "", text);
    ErgoRDPSession* session = loggingSession;
    if (session && session->callbacks.log && message->Level >= WLOG_INFO && message->Level <= WLOG_ERROR) {
        session->callbacks.log(session->callbacks.user, (ErgoRDPLogLevel)message->Level,
                               message->FunctionName ? message->FunctionName : "", text);
    }
    return TRUE;
}

static void route_log(void) {
    static wLogCallbacks callbacks = { .message = log_message };
    wLog* root = WLog_GetRoot();
    if (!root || !WLog_SetLogAppenderType(root, WLOG_APPENDER_CALLBACK)) return;
    wLogAppender* appender = WLog_GetLogAppender(root);
    if (appender) (void)WLog_ConfigureAppender(appender, "callbacks", &callbacks);
}

// MARK: - Session thread

static void* session_main(void* argument) {
    ErgoRDPSession* session = argument;
    loggingSession = session;
    rdpContext* context = session->context;
    freerdp* instance = context->instance;
    bool wasConnected = false;
    UINT32 error = 0;

    if (freerdp_client_start(context) != 0) {
        loggingSession = NULL;
        session->callbacks.ended(session->callbacks.user, false, "CLIENT_START_FAILED", "FreeRDP could not start.");
        return NULL;
    }

    if (freerdp_connect(instance)) {
        wasConnected = true;
        pthread_mutex_lock(&session->lock);
        session->active = true;
        pthread_mutex_unlock(&session->lock);
        session->callbacks.connected(session->callbacks.user);

        while (!freerdp_shall_disconnect_context(context)) {
            HANDLE handles[MAXIMUM_WAIT_OBJECTS] = { 0 };
            DWORD count = freerdp_get_event_handles(context, handles, MAXIMUM_WAIT_OBJECTS);
            if (count == 0) break;
            if (WaitForMultipleObjects(count, handles, FALSE, 250) == WAIT_FAILED) break;
            if (!freerdp_check_event_handles(context)) break;
        }
        error = freerdp_get_last_error(context);

        // From here on the main thread must not send anything. Input and resize calls are made
        // holding `lock`; clipboard calls holding `fileLock`, so wait for one in progress.
        clipboard_closing(session);
        pthread_mutex_lock(&session->fileLock);
        pthread_mutex_lock(&session->lock);
        session->active = false;
        session->display = NULL;
        session->displayReady = false;
        session->clipboard = NULL;
        pthread_mutex_unlock(&session->lock);
        pthread_mutex_unlock(&session->fileLock);
        freerdp_disconnect(instance);
    } else {
        error = freerdp_get_last_error(context);
    }
    freerdp_client_stop(context);

    const char* name = error ? freerdp_get_last_error_name(error) : "";
    const char* text = error ? freerdp_get_last_error_string(error) : "";
    // `ended` is the last callback, so nothing may be logged to the session after it.
    loggingSession = NULL;
    session->callbacks.ended(session->callbacks.user, wasConnected, name ? name : "", text ? text : "");
    return NULL;
}

// MARK: - Public interface

static void free_session(ErgoRDPSession* session) {
    if (session->file) cliprdr_file_context_free(session->file);
    if (session->converter) ClipboardDestroy(session->converter);
    if (session->fileListArrived) (void)CloseHandle(session->fileListArrived);
    free(session->localFiles);
    free(session->remoteFileList);
    free(session->heldFileList);
    pthread_mutex_destroy(&session->fileLock);
    pthread_mutex_destroy(&session->clipLock);
    if (session->context) freerdp_client_context_free(session->context);
    bridge_surface_release(session->surface);
    for (int i = 0; i < session->argc; i++) {
        if (session->argv[i]) {
            // Arguments can include a password.
            wipe(session->argv[i], strlen(session->argv[i]));
            free(session->argv[i]);
        }
    }
    free(session->argv);
    free(session->localClipboard);
    pthread_mutex_destroy(&session->lock);
    free(session);
}

ErgoRDPSession* ergordp_session_start(const char* const* arguments, int count, const ErgoRDPCallbacks* callbacks,
                                      bool fileClipboard) {
    static pthread_once_t logRouted = PTHREAD_ONCE_INIT;
    pthread_once(&logRouted, route_log);

    ErgoRDPSession* session = calloc(1, sizeof(ErgoRDPSession));
    if (!session) return NULL;
    session->callbacks = *callbacks;
    pthread_mutex_init(&session->lock, NULL);
    pthread_mutex_init(&session->fileLock, NULL);
    pthread_mutex_init(&session->clipLock, NULL);

    if (fileClipboard) {
        session->file = cliprdr_file_context_new(session);
        session->converter = ClipboardCreate();
        session->fileListArrived = CreateEvent(NULL, TRUE, FALSE, NULL);
        if (session->file && session->converter && session->fileListArrived &&
            cliprdr_file_context_set_locally_available(session->file, TRUE)) {
            session->localFileFormat = ClipboardRegisterFormat(session->converter, kFileListFormat);
        } else {
            // Carry on with text only.
            if (session->file) cliprdr_file_context_free(session->file);
            session->file = NULL;
        }
    }

    session->argc = count + 1;
    session->argv = calloc((size_t)session->argc + 1, sizeof(char*));
    if (!session->argv) { free_session(session); return NULL; }
    session->argv[0] = strdup("ergordp");
    for (int i = 0; i < count; i++) session->argv[i + 1] = strdup(arguments[i]);

    RDP_CLIENT_ENTRY_POINTS entry = { 0 };
    entry.Size = sizeof(entry);
    entry.Version = RDP_CLIENT_INTERFACE_VERSION;
    entry.ContextSize = sizeof(BridgeContext);
    entry.ClientNew = client_new;
    session->context = freerdp_client_context_new(&entry);
    if (!session->context) { free_session(session); return NULL; }
    ((BridgeContext*)session->context)->session = session;

    int parsed = freerdp_client_settings_parse_command_line(session->context->settings, session->argc, session->argv, FALSE);
    // FreeRDP has its own copy of the password now; do not keep a second one for the session's life.
    for (int i = 0; i < session->argc; i++) {
        if (session->argv[i] && strncmp(session->argv[i], "/p:", 3) == 0) wipe(session->argv[i] + 3, strlen(session->argv[i] + 3));
    }
    if (parsed != 0) {
        free_session(session);
        return NULL;
    }

    if (pthread_create(&session->thread, NULL, session_main, session) != 0) {
        free_session(session);
        return NULL;
    }
    session->threadStarted = true;
    return session;
}

void ergordp_session_stop(ErgoRDPSession* session) {
    if (!session || !session->context) return;
    freerdp_abort_connect_context(session->context);
}

void ergordp_session_release(ErgoRDPSession* session) {
    if (!session) return;
    if (session->threadStarted) pthread_join(session->thread, NULL);
    free_session(session);
}

void ergordp_session_mouse(ErgoRDPSession* session, int x, int y, int button, bool down) {
    if (x < 0) x = 0;
    if (y < 0) y = 0;
    UINT16 flags = 0;
    switch (button) {
        case 0: flags = PTR_FLAGS_MOVE; break;
        case 1: flags = PTR_FLAGS_BUTTON1; break;
        case 2: flags = PTR_FLAGS_BUTTON2; break;
        case 3: flags = PTR_FLAGS_BUTTON3; break;
        default: return;
    }
    if (button != 0 && down) flags |= PTR_FLAGS_DOWN;
    pthread_mutex_lock(&session->lock);
    if (session->active) freerdp_input_send_mouse_event(session->context->input, flags, (UINT16)x, (UINT16)y);
    pthread_mutex_unlock(&session->lock);
}

void ergordp_session_wheel(ErgoRDPSession* session, int x, int y, int delta, bool horizontal) {
    if (delta == 0) return;
    if (x < 0) x = 0;
    if (y < 0) y = 0;
    if (delta > 255) delta = 255;
    if (delta < -255) delta = -255;
    UINT16 flags = horizontal ? PTR_FLAGS_HWHEEL : PTR_FLAGS_WHEEL;
    if (delta < 0) {
        // The rotation is a 9-bit two's complement number.
        flags |= PTR_FLAGS_WHEEL_NEGATIVE | (UINT16)((0x100 + delta) & 0xFF);
    } else {
        flags |= (UINT16)(delta & 0xFF);
    }
    pthread_mutex_lock(&session->lock);
    if (session->active) freerdp_input_send_mouse_event(session->context->input, flags, (UINT16)x, (UINT16)y);
    pthread_mutex_unlock(&session->lock);
}

void ergordp_session_key(ErgoRDPSession* session, uint16_t macKeyCode, bool down, bool repeat) {
    DWORD virtualKey = GetVirtualKeyCodeFromKeycode(macKeyCode, WINPR_KEYCODE_TYPE_APPLE);
    DWORD scancode = GetVirtualScanCodeFromVirtualKeyCode(virtualKey, WINPR_KBD_TYPE_IBM_ENHANCED);
    if (scancode == 0) return;
    pthread_mutex_lock(&session->lock);
    if (session->active) freerdp_input_send_keyboard_event_ex(session->context->input, down, repeat, scancode);
    pthread_mutex_unlock(&session->lock);
}

void ergordp_session_ctrl_alt_del(ErgoRDPSession* session) {
    const DWORD control = 0x1D, alt = 0x38, del = 0x153;
    pthread_mutex_lock(&session->lock);
    if (session->active) {
        rdpInput* input = session->context->input;
        freerdp_input_send_keyboard_event_ex(input, TRUE, FALSE, control);
        freerdp_input_send_keyboard_event_ex(input, TRUE, FALSE, alt);
        freerdp_input_send_keyboard_event_ex(input, TRUE, FALSE, del);
        freerdp_input_send_keyboard_event_ex(input, FALSE, FALSE, del);
        freerdp_input_send_keyboard_event_ex(input, FALSE, FALSE, alt);
        freerdp_input_send_keyboard_event_ex(input, FALSE, FALSE, control);
    }
    pthread_mutex_unlock(&session->lock);
}

bool ergordp_session_resize(ErgoRDPSession* session, int width, int height, int scalePercent) {
    if (width < 200 || height < 200) return false;
    if (width > 8192) width = 8192;
    if (height > 8192) height = 8192;
    width &= ~1; // the protocol requires an even width
    if (scalePercent < 100) scalePercent = 100;
    if (scalePercent > 500) scalePercent = 500;

    DISPLAY_CONTROL_MONITOR_LAYOUT layout = { 0 };
    layout.Flags = DISPLAY_CONTROL_MONITOR_PRIMARY;
    layout.Width = (UINT32)width;
    layout.Height = (UINT32)height;
    // Rough physical size, as the protocol wants one: 96 dpi at 100% scale.
    layout.PhysicalWidth = (UINT32)(width * 25.4 / (0.96 * scalePercent));
    layout.PhysicalHeight = (UINT32)(height * 25.4 / (0.96 * scalePercent));
    layout.DesktopScaleFactor = (UINT32)scalePercent;
    layout.DeviceScaleFactor = scalePercent >= 180 ? 180 : (scalePercent >= 140 ? 140 : 100);

    bool sent = false;
    pthread_mutex_lock(&session->lock);
    if (session->active && session->display && session->displayReady) {
        sent = session->display->SendMonitorLayout(session->display, 1, &layout) == CHANNEL_RC_OK;
    }
    pthread_mutex_unlock(&session->lock);
    return sent;
}

void ergordp_session_set_local_clipboard(ErgoRDPSession* session, const char* text, const char* fileURIs) {
    pthread_mutex_lock(&session->fileLock);
    pthread_mutex_lock(&session->lock);
    free(session->localClipboard);
    session->localClipboard = (text && text[0]) ? strdup(text) : NULL;
    free(session->localFiles);
    session->localFiles = (session->file && fileURIs && fileURIs[0]) ? strdup(fileURIs) : NULL;
    bool hasText = session->localClipboard != NULL;
    bool hasFiles = session->localFiles != NULL;
    CliprdrClientContext* clipboard = session->active ? session->clipboard : NULL;
    pthread_mutex_unlock(&session->lock);
    // The channel cannot be torn down while `fileLock` is held, so `clipboard` stays valid.
    if (clipboard) clipboard_announce(session, clipboard, hasText, hasFiles);
    pthread_mutex_unlock(&session->fileLock);
}

bool ergordp_session_take_remote_files(ErgoRDPSession* session) {
    if (!session->file) return false;
    bool taken = false;
    pthread_mutex_lock(&session->fileLock);
    if (session->fileAttached) {
        const char* types[] = { "text/uri-list" };
        taken = cliprdr_file_context_set_local_clipboard_data(session->file, remote_file_list, session, types, 1);
    }
    pthread_mutex_unlock(&session->fileLock);
    return taken;
}

int ergordp_file_list_count(const char* fileURIs) {
    if (!fileURIs || !fileURIs[0]) return -1;
    int result = -1;
    wClipboard* converter = ClipboardCreate();
    CliprdrFileContext* file = cliprdr_file_context_new(NULL);
    if (converter && file) {
        BYTE* data = NULL;
        UINT32 size = 0, count = 0;
        UINT32 flags = CB_STREAM_FILECLIP_ENABLED | CB_FILECLIP_NO_FILE_PATHS | CB_HUGE_FILE_SUPPORT_ENABLED;
        if (file_list_from_uris(converter, file, flags, fileURIs, &data, &size, &count) == CHANNEL_RC_OK) result = (int)count;
        free(data);
    }
    if (file) cliprdr_file_context_free(file);
    if (converter) ClipboardDestroy(converter);
    return result;
}
