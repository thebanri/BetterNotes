pragma ComponentBehavior: Bound

import QtQuick
import QtQuick.Controls
import QtQuick.Layouts
import QtQuick.Dialogs
import BetterNotes.App
import "../themes" as Themes
import "../components" as UI
import "WindowPlacement.js" as Placement
import "../components/Reminders.js" as Reminders

ApplicationWindow {
    id: noteWindow
    required property string noteId
    property alias editorBackend: backend
    property alias imageAnimator: gifs
    property alias imageFormatter: formatter
    property alias imageMenu: imageMenu
    property alias imagePreviewWindow: imagePreview
    property alias findBarItem: findBar
    readonly property int linkHoverCursor: editorMouse.cursorShape
    property alias reminderEditor: reminderEditor
    // "<unix seconds>|<recurrence>" or "", reread whenever it may have changed.
    property string reminder: ""

    function refreshReminder() {
        reminder = initialized || backend.ready ? backend.noteReminder(noteId) : ""
    }

    function editReminder() {
        if (collapsed) toggleCollapsed()
        refreshReminder()
        reminderEditor.openFor(titleEditor.text, reminder)
    }
    property alias theme: theme
    property bool collapsed: false
    property bool initialized: false
    property bool retiring: false
    property bool placing: false
    property bool explicitClose: false
    property int expandedWidth: 380
    property int expandedHeight: 360
    property int normalX: 0
    property int normalY: 0
    property string normalScreen: ""
    property bool displaced: false
    readonly property bool canPosition: platformInfo.canPositionWindows(Qt.platform.pluginName)
    readonly property int collapsedHeight: 46

    signal saved()
    signal dismissed(string id)
    signal quitRequested()
    signal libraryRequested()
    signal newNoteRequested()
    // Locking needs the master password, which the library asks for.
    signal lockRequested(string id, bool locked)
    // Emitted for every clicked link, before deciding whether it may open.
    signal linkClicked(string link)

    property bool alwaysOnTop: false
    // Set by the library when it opens the note with "Open notes in front":
    // the note sits above other windows like a pinned one until the user
    // switches to another app.
    property bool inFront: false
    readonly property bool onTop: alwaysOnTop || inFront
    Connections {
        target: Qt.application
        function onStateChanged() {
            if (Qt.application.state !== Qt.ApplicationActive) noteWindow.inFront = false
        }
    }
    // Asked for by the library: show the note as a desktop widget where this
    // session can (see DesktopWidgets), so "show desktop" leaves it in place.
    property bool widgetMode: false
    // The note really is a widget. Widgets are moved and resized by the app,
    // never by the window manager, and cannot be minimized.
    property bool widget: false
    // Library-wide preference: unpinned notes stay beneath ordinary windows.
    property bool stayBelow: true
    // Invisible caption suffix naming this note's layer. Wayland gives a client
    // no way to set its own layer, so on KDE Plasma the desktop integration's
    // KWin script reads it from the caption and applies keep-below/keep-above.
    // Must match the markers in crates/core/src/desktop.rs.
    readonly property string layerMarker: onTop ? "\u2064" : (stayBelow ? "\u2063" : "")
    // Invisible caption key naming this note (its id as Unicode tag digits,
    // U+E0030..U+E0039). The KWin script uses it to ask WindowPlacement where
    // the note belongs, since Wayland lets no client position its own windows.
    readonly property string noteKeyMarker: noteId.split("").map(function(digit) {
        return String.fromCodePoint(0xE0030 + Number(digit))
    }).join("")
    // Shared WindowPlacement service from the library; null in tests.
    property var placement: null
    property string noteTint: "yellow"
    property string noteFontFamily: "default"
    property int noteFontSize: 13
    // The family the note text is drawn in. "default" means the desktop's own
    // font: an empty family would fall back to a monospace font instead.
    readonly property string editorFontFamily: noteFontFamily === "default" || noteFontFamily === ""
        ? Qt.application.font.family : noteFontFamily
    property bool isRichText: false

    property bool loadingContent: false
    property bool presenting: false
    property string lastSyncedTitle: ""
    property string lastSyncedContent: ""
    readonly property string noteTitle: titleEditor.text
    readonly property bool hasTextSelection: contentEditor.selectionStart !== contentEditor.selectionEnd
    readonly property string plainContent: contentEditor.text.length ? contentEditor.getText(0, contentEditor.length).replace(/[\u2028\u2029]/g, "\n") : ""
    property alias settingsWindow: settingsModal

    function syncTitle() {
        if (loadingContent || titleEditor.text === lastSyncedTitle) return
        backend.editTitle(titleEditor.text)
        lastSyncedTitle = titleEditor.text
        autosave.restart()
    }

    function markContentEdited() {
        if (loadingContent) return
        backend.editContent(contentEditor.text)
        lastSyncedContent = contentEditor.text
        autosave.restart()
    }

    // Read the backend only on external changes. A live text binding would feed
    // serialized HTML back into the document and reset selection/undo history.
    function loadContent() {
        if (loadingContent) return
        loadingContent = true
        titleEditor.text = backend.draftTitle
        lastSyncedTitle = titleEditor.text
        isRichText = checkRichText(backend.draftContent)
        contentEditor.textFormat = isRichText ? TextEdit.RichText : TextEdit.PlainText
        contentEditor.text = backend.draftContent
        formatter.prepare(contentEditor.textDocument)
        if (isRichText) {
            formatter.restoreCodeFont(contentEditor.textDocument)
            // Older notes kept images inside paragraphs of text.
            formatter.separateImages(contentEditor.textDocument)
        }
        lastSyncedContent = contentEditor.text
        typedLength = contentEditor.length
        loadingContent = false
        Qt.callLater(updateCodeBoxes)
        Qt.callLater(updateCheckBoxes)
        selectedImage = -1
        gifs.refresh()
    }

    function ensureRichText() {
        if (isRichText) return
        const start = contentEditor.selectionStart
        const end = contentEditor.selectionEnd
        // Switching textFormat reinterprets its input. Escape plain text once
        // so literal tags, ampersands, whitespace and line breaks survive.
        const plain = contentEditor.getText(0, contentEditor.length)
            .replace(/\r\n/g, "\n")
            .replace(/[\u2028\u2029]/g, "\n")
        const escaped = plain.replace(/&/g, "&amp;").replace(/</g, "&lt;").replace(/>/g, "&gt;")
        const paragraphs = escaped.split("\n").map(function(line) {
            return '<p style="white-space: pre-wrap; margin: 0;">' + (line || "<br>") + '</p>'
        }).join("")
        loadingContent = true
        isRichText = true
        contentEditor.text = ""
        contentEditor.textFormat = TextEdit.RichText
        contentEditor.text = "<html><body>" + paragraphs + "</body></html>"
        loadingContent = false
        contentEditor.select(start, end)
        markContentEdited()
    }

    function prepareSelection() {
        if (!hasTextSelection) return false
        ensureRichText()
        contentEditor.forceActiveFocus()
        return true
    }

    function checkRichText(content) {
        if (!content || content.length === 0) return false
        const trimmed = content.replace(/^\s+/, "")
        return trimmed.startsWith("<!DOCTYPE HTML") ||
               trimmed.startsWith("<!doctype html") ||
               (trimmed.startsWith("<html") && content.indexOf("<body") !== -1) ||
               content.indexOf('name="qrichtext"') !== -1
    }

    readonly property color activeBg: theme.noteTint(noteTint, "bg")
    readonly property color activeHeader: theme.noteTint(noteTint, "header")
    readonly property color activeBorder: theme.noteTint(noteTint, "border")

    // QObject ownership belongs to the library; these remain independent windows.
    // Unpinned notes stay on bottom (desktop level) while stayBelow is set;
    // pinned notes stay on top. The window hints below only work on X11:
    // Wayland has no protocol for a client to place itself in a layer. There,
    // KDE Plasma applies the layer from layerMarker; other Wayland desktops
    // treat a note as an ordinary window.
    //
    // Deliberately not Qt.Tool. On X11 Qt makes a tool window without a
    // transient parent transient for the whole application group
    // (WM_TRANSIENT_FOR = client leader), and the window manager then raises
    // every note along with the library whenever the library is activated --
    // straight over other applications, keep-below or not. Hiding notes from
    // the taskbar and switcher is done by the desktop integration instead.
    transientParent: null
    flags: Qt.Window | Qt.FramelessWindowHint
        | (onTop ? Qt.WindowStaysOnTopHint : (stayBelow ? Qt.WindowStaysOnBottomHint : 0))
    // Flipped to ask the KDE Plasma integration to move the note to the
    // position the library gave it (see arrangeNotes in Main.qml).
    property bool arrangeMarker: false
    title: (titleEditor.text.trim().length ? titleEditor.text : qsTr("Untitled note")) + " — BetterNotes" + layerMarker + noteKeyMarker + (arrangeMarker ? "\u2062" : "")
    width: 380
    height: 360
    minimumWidth: 240
    // Kept in step with collapsed by resizeHeight().
    minimumHeight: 180
    maximumHeight: 16384
    visible: false
    // The surface must stay opaque. A translucent sticky note leaves stale
    // pixels behind on Wayland/KWin every time an interactive resize shrinks it,
    // so a quick drag smears copies of the old frames across the desktop. That
    // rules out window-level rounded corners, which need an alpha channel; the
    // rounded header pill and toolbar carry the soft look instead.
    color: noteWindow.activeBg

    background: Rectangle {
        id: windowCard
        color: noteWindow.activeBg
        border.width: 1
        border.color: noteWindow.activeBorder
    }

    // The library passes its appearance and shortcuts, so changes reach open
    // notes at once; a note on its own reads them from its backend.
    property string appearanceMode: ""
    property string appearanceAccent: ""
    property var keys: ({})
    KeySequences { id: keySequences }
    // A shortcut as this desktop writes it, for tooltips.
    function shortcutText(action, fallback) {
        return keySequences.display(keys[action] || fallback)
    }
    Themes.Theme {
        id: theme
        themeMode: noteWindow.appearanceMode || backend.themeMode
        accentColor: noteWindow.appearanceAccent || backend.accentColor
    }
    NotesBackend { id: backend; objectName: "notesBackend" }
    Connections {
        target: backend
        function onDraftContentChanged() {
            if (!noteWindow.presenting) noteWindow.loadContent()
        }
    }
    ApplicationInfo { id: platformInfo }
    DesktopWidgets { id: desktopWidgets }
    TextFormatter { id: formatter }
    // GIFs play only while someone can see them.
    ImageAnimator {
        id: gifs
        document: contentEditor.textDocument
        running: noteWindow.visible && !noteWindow.collapsed
            && noteWindow.visibility !== Window.Minimized
    }

    function present(fallbackScreen) {
        presenting = true
        if (!backend.initializeNote(noteId)) {
            presenting = false
            return false
        }
        collapsed = backend.savedCollapsed()
        const savedColor = backend.noteColor()
        if (savedColor && savedColor.length > 0) noteTint = savedColor
        const savedFont = backend.noteFontFamily()
        if (savedFont && savedFont.length > 0) noteFontFamily = savedFont
        const savedSize = backend.noteFontSize()
        if (savedSize > 0) noteFontSize = savedSize
        loadContent()
        presenting = false
        widget = widgetMode && desktopWidgets.mode() !== ""
        place({x: backend.savedX(), y: backend.savedY(), width: backend.savedWidth(),
            height: backend.savedHeight(), screen: backend.savedScreen(),
            positioned: backend.savedPositioned()}, fallbackScreen, false)
        initialized = true
        // Register before the window appears: the window manager asks for the
        // saved position as soon as it maps the window.
        if (widget)
            widget = desktopWidgets.attach(noteWindow, widgetAbove, displaced ? x : normalX, displaced ? y : normalY)
        else if (placement)
            placement.track(noteId, backend.savedPositioned(), backend.savedX(), backend.savedY())
        show()
        if (!collapsed) titleEditor.forceActiveFocus()
        persist(true)
        refreshReminder()
        refreshAttachments()
        return true
    }

    function place(state, fallbackScreen, recover) {
        const fitted = Placement.fit(state, Application.screens, fallbackScreen, recover)
        if (!fitted) return
        placing = true
        screen = fitted.screen
        expandedWidth = fitted.width
        expandedHeight = fitted.height
        width = expandedWidth
        resizeHeight(collapsed ? collapsedHeight : expandedHeight)

        const wasDisplaced = !recover && !!(state.screen && state.screen.length > 0) && !fitted.matched
        displaced = wasDisplaced

        if (state.positioned || recover || canPosition || widget) {
            x = fitted.x
            y = fitted.y
        }
        if (displaced) {
            normalScreen = state.screen
            normalX = state.positioned ? state.x : fitted.x
            normalY = state.positioned ? state.y : fitted.y
            if (widget) {
                desktopWidgets.settle(noteWindow, fitted.x, fitted.y)
            }
        } else {
            normalScreen = screen.name
            if (widget) {
                // Widgets go exactly where the app puts them.
                normalX = fitted.x
                normalY = fitted.y
                desktopWidgets.settle(noteWindow, normalX, normalY)
            } else if (canPosition) {
                normalX = (x !== 0 || y !== 0) ? x : (state.x || fitted.x)
                normalY = (x !== 0 || y !== 0) ? y : (state.y || fitted.y)
            } else {
                // Where the window really is comes only from the window manager
                // (WindowPlacement); a computed default must not be saved as if
                // the user had put the note there.
                normalX = state.positioned ? state.x : 0
                normalY = state.positioned ? state.y : 0
            }
        }
        placing = false
    }

    // Applies the note's intended layer after the user toggles the pin.
    //
    // Only X11 honours both directions. On Wayland a client cannot restack
    // itself: lower() is a no-op and the stays-on-bottom hint is ignored, so an
    // unpinned note keeps whatever position the compositor gave it. Never call
    // this to "tidy up" a window that is already where the user left it -- on
    // Wayland the raise() half is the only part that takes effect.
    function restoreStacking() {
        if (!initialized || retiring) return
        if (widget) desktopWidgets.setAbove(noteWindow, widgetAbove)
        else if (onTop) raise()
        else if (stayBelow) lower()
    }

    function recover(fallbackScreen) {
        if (widget) show()
        else showNormal()
        displaced = false
        place({width: expandedWidth, height: expandedHeight, positioned: false}, fallbackScreen, true)
        persist(true)
        requestActivate()
    }

    function captureGeometry() {
        if (!initialized || placing || retiring || visibility !== Window.Windowed) return
        expandedWidth = width
        if (!collapsed) expandedHeight = height
        if (displaced) return
        // On Wayland x and y are not the window's position, so they must not
        // overwrite one reported by the window manager.
        if (canPosition && (x !== 0 || y !== 0)) {
            normalX = x
            normalY = y
        }
        normalScreen = screen ? screen.name : ""
        geometrySave.restart()
    }

    // Widgets sit above other windows while pinned, or when the library does
    // not keep notes beneath them; otherwise below.
    readonly property bool widgetAbove: onTop || !stayBelow

    // Moves a widget to a global position, as long as the middle of its
    // header stays on some screen.
    function moveWidgetTo(nextX, nextY) {
        const screens = Application.screens
        if (!Placement.screenAt(screens, nextX + width / 2, nextY + 20)) {
            if (Placement.screenAt(screens, nextX + width / 2, normalY + 20)) nextY = normalY
            else if (Placement.screenAt(screens, normalX + width / 2, nextY + 20)) nextX = normalX
            else return
        }
        if (nextX === normalX && nextY === normalY && !displaced) return
        displaced = false
        normalX = nextX
        normalY = nextY
        normalScreen = Placement.screenAt(screens, nextX + width / 2, nextY + 20).name
        // A note dragged onto another screen moves there at once; otherwise it
        // would vanish past the edge of its old screen until the drag ended.
        if (widgetGesture === "move" && gestureRelative)
            desktopWidgets.settle(noteWindow, normalX, normalY)
        else
            desktopWidgets.move(noteWindow, normalX, normalY)
        geometrySave.restart()
    }

    // Moving or resizing a widget with the mouse: "move" or "resize", the
    // edges being dragged, and the note's rectangle at the press.
    property string widgetGesture: ""
    property int gestureEdges: 0
    property bool gestureActive: false
    property rect gestureStart: Qt.rect(0, 0, 0, 0)
    // Pointer motion comes from the compositor as relative motion where it
    // can (layer-shell surfaces); otherwise from positions within the
    // window, globally, measured from gesturePointer.
    property bool gestureRelative: false
    property point gesturePointer: Qt.point(0, 0)

    // X11 reports where the window is in x and y; a layer-shell surface is
    // where the app last put it, which a drag measured this way lags behind.
    function pointerInWindow(item, mouse) {
        const inWindow = item.mapToItem(null, mouse.x, mouse.y)
        return canPosition ? Qt.point(x + inWindow.x, y + inWindow.y)
            : Qt.point(normalX + inWindow.x, normalY + inWindow.y)
    }

    function beginWidgetGesture(kind, edges, item, mouse) {
        widgetGesture = kind
        gestureEdges = edges
        gestureActive = false
        gestureStart = Qt.rect(normalX, normalY, width, height)
        gestureRelative = desktopWidgets.trackPointer()
        if (!gestureRelative) gesturePointer = pointerInWindow(item, mouse)
    }

    function continueWidgetGesture(item, mouse) {
        if (widgetGesture === "" || gestureRelative) return
        const pointer = pointerInWindow(item, mouse)
        applyWidgetGesture(pointer.x - gesturePointer.x, pointer.y - gesturePointer.y)
    }

    function applyWidgetGesture(dx, dy) {
        dx = Math.round(dx)
        dy = Math.round(dy)
        if (widgetGesture === "move") {
            if (!gestureActive && Math.abs(dx) <= 3 && Math.abs(dy) <= 3) return
            gestureActive = true
            moveWidgetTo(gestureStart.x + dx, gestureStart.y + dy)
        } else if (widgetGesture === "resize") {
            gestureActive = true
            if (gestureEdges & Qt.RightEdge) width = Math.max(minimumWidth, gestureStart.width + dx)
            if (gestureEdges & Qt.LeftEdge) {
                width = Math.max(minimumWidth, gestureStart.width - dx)
                moveWidgetTo(gestureStart.x + gestureStart.width - width, normalY)
            }
            if ((gestureEdges & Qt.BottomEdge) && !collapsed)
                height = Math.max(minimumHeight, gestureStart.height + dy)
        }
    }

    function endWidgetGesture() {
        desktopWidgets.stopTracking()
        if (widgetGesture === "move" && gestureActive)
            desktopWidgets.settle(noteWindow, normalX, normalY)
        widgetGesture = ""
        gestureActive = false
    }

    Connections {
        target: desktopWidgets
        function onPointerMoved(dx, dy) {
            if (noteWindow.gestureRelative) noteWindow.applyWidgetGesture(dx, dy)
        }
        function onPointerReleased() {
            if (noteWindow.widgetGesture !== "" && noteWindow.gestureRelative) noteWindow.endWidgetGesture()
        }
    }

    // The window manager reports where the note is (see WindowPlacement).
    function moveReported(reportedX, reportedY) {
        displaced = false
        normalX = reportedX
        normalY = reportedY
        // Qt's screen lags behind the compositor's move; the reported spot is exact.
        const at = Placement.screenAt(Application.screens, reportedX + width / 2, reportedY + 20)
        normalScreen = at ? at.name : (screen ? screen.name : "")
        if (initialized && !retiring) persist(true)
    }

    function persist(open) {
        geometrySave.stop()
        const isPositioned = (normalX !== 0 || normalY !== 0) || backend.savedPositioned()
        return backend.saveWindow(normalX, normalY, expandedWidth, expandedHeight,
            normalScreen, collapsed, isPositioned, open)
    }

    function flush() {
        // The installed Qt metadata exposes QObject without QInputMethod methods.
        // qmllint disable missing-property
        Qt.inputMethod.commit()
        // qmllint enable missing-property
        if (tagsEditor.text.trim().length > 0) {
            addTags(tagsEditor.text)
            tagsEditor.text = ""
        }
        tagsEditor.focus = false
        titleEditor.focus = false
        contentEditor.focus = false
        linkScan.stop()
        autosave.stop()
        autosaveRetry.stop()
        if (initialized && !loadingContent) {
            if (titleEditor.text !== lastSyncedTitle) {
                backend.editTitle(titleEditor.text)
                lastSyncedTitle = titleEditor.text
            }
            if (contentEditor.text !== lastSyncedContent) {
                backend.editContent(contentEditor.text)
                lastSyncedContent = contentEditor.text
            }
        }
        const success = backend.save()
        if (success) saved()
        return success
    }

    function prepareQuit() { return flush() && persist(true) }

    function dismissNote() {
        explicitClose = true
        close()
    }

    function showDialog(dialog) {
        if (collapsed) toggleCollapsed()
        dialog.open()
    }

    // Sets the height and the limits for the collapsed state so the window is
    // resized only once. A limit changed first resizes the window on its own
    // (expanding went 46 -> 180 -> full height), and on Wayland the compositor
    // shows the frame drawn for the size in between stretched to the next one.
    function resizeHeight(target) {
        if (target > height) maximumHeight = collapsed ? collapsedHeight : 16384
        else minimumHeight = collapsed ? collapsedHeight : 180
        height = target
        minimumHeight = collapsed ? collapsedHeight : 180
        maximumHeight = collapsed ? collapsedHeight : 16384
    }

    function toggleCollapsed() {
        if (!collapsed && !flush()) return
        if (visibility !== Window.Windowed) showNormal()
        placing = true
        collapsed = !collapsed
        resizeHeight(collapsed ? collapsedHeight : expandedHeight)
        placing = false
        if (!collapsed) {
            Qt.callLater(updateCodeBoxes)
            Qt.callLater(updateCheckBoxes)
            gifs.refresh()
        }
        persist(true)
    }

    function deleteConfirmed() {
        settingsModal.close()
        if (!backend.deleteNote()) return false
        retiring = true
        saved()
        close()
        return true
    }

    // Let widgetAbove and flags settle before restacking. Change handlers can
    // run before those bindings update, otherwise the layer lags one click
    // behind the pin. callLater also coalesces rapid changes to the final state.
    onOnTopChanged: if (initialized && !retiring) Qt.callLater(restoreStacking)
    onStayBelowChanged: if (initialized && !retiring) Qt.callLater(restoreStacking)
    onXChanged: captureGeometry()
    onYChanged: captureGeometry()
    onWidthChanged: captureGeometry()
    onHeightChanged: captureGeometry()
    onScreenChanged: captureGeometry()
    onClosing: function(close) {
        settingsModal.close()
        if (!retiring) {
            if (!flush()) {
                explicitClose = false
                close.accepted = false
                return
            }
            if (explicitClose) {
                if (!persist(false)) {
                    explicitClose = false
                    close.accepted = false
                    return
                }
            } else {
                persist(true)
            }
        }
        geometrySave.stop()
        linkScan.stop()
        autosave.stop()
        autosaveRetry.stop()
        dismissed(noteId)
    }

    Connections {
        target: Application
        function onScreensChanged() {
            if (!noteWindow.initialized || noteWindow.retiring) return
            const screens = Application.screens
            const hasTarget = Placement.hasScreen(screens, noteWindow.normalScreen)

            if (noteWindow.displaced) {
                if (hasTarget) {
                    noteWindow.displaced = false
                    noteWindow.place({
                        x: noteWindow.normalX,
                        y: noteWindow.normalY,
                        width: noteWindow.expandedWidth,
                        height: noteWindow.expandedHeight,
                        screen: noteWindow.normalScreen,
                        positioned: true
                    }, noteWindow.screen, false)
                    if (noteWindow.placement) {
                        noteWindow.placement.track(noteWindow.noteId, true, noteWindow.normalX, noteWindow.normalY)
                        noteWindow.arrangeMarker = !noteWindow.arrangeMarker
                    }
                    noteWindow.persist(true)
                }
            } else {
                if (noteWindow.normalScreen && !hasTarget) {
                    noteWindow.displaced = true
                    noteWindow.place({
                        x: noteWindow.normalX,
                        y: noteWindow.normalY,
                        width: noteWindow.expandedWidth,
                        height: noteWindow.expandedHeight,
                        screen: noteWindow.normalScreen,
                        positioned: noteWindow.canPosition || noteWindow.widget || backend.savedPositioned()
                    }, null, false)
                } else if (hasTarget) {
                    noteWindow.place({
                        x: noteWindow.normalX,
                        y: noteWindow.normalY,
                        width: noteWindow.expandedWidth,
                        height: noteWindow.expandedHeight,
                        screen: noteWindow.normalScreen,
                        positioned: noteWindow.canPosition || noteWindow.widget || backend.savedPositioned()
                    }, noteWindow.screen, false)
                    noteWindow.persist(true)
                }
            }
        }
    }

    Timer { id: geometrySave; interval: 500; onTriggered: noteWindow.persist(true) }
    // Links are formatted a moment after typing pauses, not on every keystroke.
    Timer {
        id: linkScan
        interval: 350
        onTriggered: {
            noteWindow.linkifyContent()
            gifs.refresh()
        }
    }
    Timer {
        id: autosave
        interval: 500
        onTriggered: {
            if (backend.save()) {
                autosaveRetry.stop()
                noteWindow.saved()
            } else if (backend.dirty && backend.errorMessage.indexOf("another process") < 0) {
                // Retry transient lock/storage errors automatically so edits are not left unsaved.
                autosaveRetry.restart()
            }
        }
    }
    Timer {
        id: autosaveRetry
        interval: 2000
        onTriggered: {
            if (backend.dirty && backend.save()) noteWindow.saved()
        }
    }

    header: Item {
        id: headerContainer
        height: noteWindow.collapsedHeight

        Rectangle {
            id: headerBar
            anchors.fill: parent
            anchors.margins: 5
            color: noteWindow.activeHeader
            radius: height / 2
            antialiasing: true
            border.width: 1
            border.color: noteWindow.activeBorder
        }

        MouseArea {
            id: headerDrag
            anchors.fill: parent
            z: 0
            acceptedButtons: Qt.LeftButton
            property point clickPos: Qt.point(0, 0)
            onPressed: function(mouse) {
                clickPos = Qt.point(mouse.x, mouse.y)
                if (noteWindow.widget) noteWindow.beginWidgetGesture("move", 0, headerDrag, mouse)
            }
            onPositionChanged: function(mouse) {
                if (!pressed) return
                if (noteWindow.widget) {
                    noteWindow.continueWidgetGesture(headerDrag, mouse)
                    return
                }
                var dx = Math.abs(mouse.x - clickPos.x)
                var dy = Math.abs(mouse.y - clickPos.y)
                if (dx > 3 || dy > 3) {
                    noteWindow.displaced = false
                    noteWindow.startSystemMove()
                }
            }
            onReleased: if (noteWindow.widget) noteWindow.endWidgetGesture()
            // Moving onto another screen replaces the surface, which cancels
            // the press; a tracked drag ends on pointerReleased instead.
            onCanceled: if (noteWindow.widget && !noteWindow.gestureRelative) noteWindow.endWidgetGesture()
            onDoubleClicked: noteWindow.toggleCollapsed()
        }

        // The header has no tooltips. A collapsed note is only as
        // tall as this header, so a tooltip lands on top of the buttons; the
        // button under it then loses hover, the tooltip closes, the button is
        // hovered again and it reopens, over and over, swallowing the click
        // that should expand the note. Their names stay for screen readers.
        RowLayout {
            anchors.fill: parent
            anchors.leftMargin: 10
            anchors.rightMargin: 10
            spacing: 3
            z: 1

            UI.StyledButton {
                iconName: "plus"
                iconSize: 14
                theme: noteWindow.theme
                variant: "ghost"
                implicitHeight: 28
                implicitWidth: 28
                padding: 0
                Accessible.name: qsTr("New Note")
                onClicked: noteWindow.newNoteRequested()
            }

            UI.StyledButton {
                iconName: noteWindow.collapsed ? "chevron-down" : "chevron-up"
                iconSize: 14
                theme: noteWindow.theme
                variant: "ghost"
                implicitHeight: 28
                implicitWidth: 28
                padding: 0
                Accessible.name: noteWindow.collapsed ? qsTr("Expand Note") : qsTr("Collapse Note")
                onClicked: noteWindow.toggleCollapsed()
            }

            // The reminder, when the note has one and there is room.
            Rectangle {
                objectName: "headerReminder"
                visible: noteWindow.reminder.length > 0 && !noteWindow.collapsed && noteWindow.width >= 340
                implicitWidth: headerReminderRow.implicitWidth + 12
                implicitHeight: 22
                radius: 11
                color: theme.isDark ? Qt.rgba(1, 1, 1, 0.1) : Qt.rgba(0, 0, 0, 0.07)
                Layout.alignment: Qt.AlignVCenter
                RowLayout {
                    id: headerReminderRow
                    anchors.fill: parent
                    anchors.leftMargin: 6
                    anchors.rightMargin: 6
                    spacing: 4
                    UI.AppIcon { name: "bell"; size: 11; color: theme.noteText }
                    Label {
                        text: Reminders.describeShort(noteWindow.reminder)
                        textFormat: Text.PlainText
                        elide: Text.ElideRight
                        font.pixelSize: 11
                        color: theme.noteText
                        Layout.fillWidth: true
                    }
                }
                TapHandler { onTapped: noteWindow.editReminder() }
                HoverHandler { cursorShape: Qt.PointingHandCursor }
            }

            UI.AppIcon {
                objectName: "lockedMark"
                visible: backend.isLocked && !noteWindow.collapsed
                name: "lock"
                size: 13
                color: theme.noteTextSecondary
                Layout.alignment: Qt.AlignVCenter
                Accessible.role: Accessible.StaticText
                Accessible.name: qsTr("Locked: the text is encrypted with your password")
            }

            UI.StatusBadge {
                // A narrow note gives the room to the reminder.
                visible: noteWindow.width >= (noteWindow.reminder.length > 0 ? 440 : 320) && !noteWindow.collapsed
                dirty: backend.dirty
                theme: noteWindow.theme
                Layout.alignment: Qt.AlignVCenter
            }

            Label {
                Layout.fillWidth: true
                text: noteWindow.collapsed ? (titleEditor.text.trim() || qsTr("Untitled note")) : ""
                textFormat: Text.PlainText
                font.pixelSize: 12
                font.weight: Font.DemiBold
                color: theme.noteText
                elide: Text.ElideRight
                visible: noteWindow.collapsed
            }

            Item {
                Layout.fillWidth: true
                visible: !noteWindow.collapsed
            }

            UI.StyledButton {
                id: pinBtn
                objectName: "pinButton"
                iconName: "pin"
                iconSize: 15
                theme: noteWindow.theme
                variant: noteWindow.alwaysOnTop ? "accent" : "ghost"
                implicitHeight: 28
                implicitWidth: 28
                padding: 0
                Accessible.name: noteWindow.alwaysOnTop ? qsTr("Always on Top (Active) — Click to stay on Desktop") : qsTr("On Desktop (Always on Bottom) — Click to Pin on Top")
                onClicked: {
                    noteWindow.alwaysOnTop = !noteWindow.alwaysOnTop
                }
            }

            UI.StyledButton {
                id: reminderBtn
                objectName: "reminderButton"
                iconName: "bell"
                iconSize: 15
                theme: noteWindow.theme
                variant: noteWindow.reminder.length > 0 ? "accent" : "ghost"
                implicitHeight: 28
                implicitWidth: 28
                padding: 0
                Accessible.name: noteWindow.reminder.length > 0
                    ? qsTr("Reminder: %1").arg(Reminders.describe(noteWindow.reminder))
                    : qsTr("Add a reminder")
                onClicked: noteWindow.editReminder()
            }

            UI.StyledButton {
                id: settingsBtn
                iconName: "settings"
                iconSize: 16
                theme: noteWindow.theme
                variant: settingsModal.visible ? "accent" : "ghost"
                implicitHeight: 28
                implicitWidth: 28
                padding: 0
                Accessible.name: qsTr("Note Settings & Color")
                onClicked: {
                    settingsModal.openCentered(noteWindow)
                }
            }

            UI.StyledButton {
                id: closeBtn
                objectName: "closeButton"
                iconName: "x"
                iconSize: 14
                theme: noteWindow.theme
                variant: "ghost"
                implicitHeight: 28
                implicitWidth: 28
                padding: 0
                Accessible.name: qsTr("Close Note")
                onClicked: noteWindow.dismissNote()
            }
        }
    }

    // Formats web addresses in the note as links. Links need character formats,
    // so a plain-text note that gains an address becomes rich text first.
    function linkifyContent() {
        if (loadingContent || collapsed) return
        if (!isRichText) {
            if (!formatter.containsLink(plainContent)) return
            ensureRichText()
        }
        if (formatter.linkify(contentEditor.textDocument, theme.link) > 0) {
            markContentEdited()
        }
    }

    // The link under a point in the editor's own coordinates, or "".
    //
    // Not TextEdit.linkAt(): in this editor it answers about 16px up and to the
    // left of where the text is drawn. positionAt()/positionToRectangle() map
    // correctly, but positionAt() snaps to the nearest caret position, so check
    // that the point really lies on the character before or after it --
    // otherwise clicking past the end of a line would open a link at its end.
    function characterAt(x, y) {
        const position = contentEditor.positionAt(x, y)
        for (const character of [position - 1, position]) {
            if (character < 0 || character >= contentEditor.length) continue
            const from = contentEditor.positionToRectangle(character)
            const to = contentEditor.positionToRectangle(character + 1)
            if (from.y !== to.y) continue // the character ends a wrapped line
            if (x >= Math.min(from.x, to.x) && x < Math.max(from.x, to.x)
                    && y >= from.y && y < from.y + from.height)
                return character
        }
        return -1
    }

    function linkAt(x, y) {
        const character = characterAt(x, y)
        return character < 0 ? "" : formatter.anchorAt(contentEditor.textDocument, character)
    }

    // ---- Images -----------------------------------------------------------

    // Document position of the image selected for resizing, or -1.
    property int selectedImage: -1
    property rect selectedImageRect: Qt.rect(0, 0, 0, 0)
    readonly property int maxImageWidth: Math.max(48, Math.round(contentEditor.width - 8))
    readonly property var imageSuffixes: ["png", "jpg", "jpeg", "gif", "webp", "bmp", "svg"]

    function isImageUrl(url) {
        const path = url.toString().split(/[?#]/)[0].toLowerCase()
        if (!path.startsWith("file:")) return false
        return imageSuffixes.indexOf(path.substring(path.lastIndexOf(".") + 1)) >= 0
    }

    // Selects the image under a point so it can be resized or deleted.
    function selectImageAt(x, y) {
        const character = characterAt(x, y)
        if (character < 0 || !formatter.imageAt(contentEditor.textDocument, character).name) return false
        contentEditor.select(character, character + 1)
        selectedImage = character
        updateImageSelection()
        return true
    }

    function updateImageSelection() {
        if (selectedImage < 0) return
        const image = formatter.imageAt(contentEditor.textDocument, selectedImage)
        if (!image.name) {
            selectedImage = -1
            return
        }
        const start = contentEditor.positionToRectangle(selectedImage)
        selectedImageRect = Qt.rect(start.x, start.y, image.width, image.height)
    }

    function resizeSelectedImage(width) {
        if (selectedImage < 0) return
        const clamped = Math.max(24, Math.min(maxImageWidth, Math.round(width)))
        if (formatter.resizeImage(contentEditor.textDocument, selectedImage, clamped)) {
            contentEditor.select(selectedImage, selectedImage + 1)
            updateImageSelection()
            markContentEdited()
        }
    }

    // Offers to save a copy of the selected image under its original name.
    function saveSelectedImage() {
        if (selectedImage < 0) return
        const source = formatter.imageAt(contentEditor.textDocument, selectedImage).name
        if (!source) return
        const name = backend.imageFileName(source)
        const suffix = name.substring(name.lastIndexOf(".") + 1).toLowerCase()
        saveImageDialog.source = source
        saveImageDialog.nameFilters = suffix.length > 0 && suffix !== name.toLowerCase()
            ? [qsTr("%1 image (*.%2)").arg(suffix.toUpperCase()).arg(suffix), qsTr("All files (*)")]
            : [qsTr("All files (*)")]
        saveImageDialog.selectedFile = saveImageDialog.currentFolder + "/" + encodeURIComponent(name)
        saveImageDialog.open()
    }

    // Inserts an image already stored as an attachment, on its own line.
    function insertStoredImage(stored, position) {
        const width = formatter.fittedImageWidth(stored, maxImageWidth)
        if (width <= 0) return position
        ensureRichText()
        const at = Math.max(0, Math.min(position, contentEditor.length))
        const end = formatter.insertImageParagraph(contentEditor.textDocument, at, stored, width)
        if (end < 0) return position
        contentEditor.forceActiveFocus()
        contentEditor.cursorPosition = Math.min(end, contentEditor.length)
        markContentEdited()
        gifs.refresh()
        return end
    }

    // Copies each image into the note's attachments and inserts it at the
    // position, each on its own line, at most as wide as the note.
    function insertImages(urls, position) {
        let inserted = 0
        for (let i = 0; i < urls.length; ++i) {
            const url = urls[i].toString()
            if (!isImageUrl(url) || formatter.fittedImageWidth(url, maxImageWidth) <= 0) continue
            const stored = backend.attachImage(url)
            if (!stored || stored.length === 0) continue
            position = insertStoredImage(stored, position)
            ++inserted
        }
        return inserted
    }

    // ---- Lists ------------------------------------------------------------

    // Typing "- ", "* ", ". " or "1. " at the start of a line starts a list.
    function continueList() {
        if (isRichText) {
            formatter.uncheckNewItem(contentEditor.textDocument, contentEditor.cursorPosition)
            if (contentEditor.text !== lastSyncedContent) markContentEdited()
        }
        const position = contentEditor.cursorPosition
        if (position < 2 || contentEditor.getText(position - 1, position) !== " ") return
        if (!isRichText) {
            if (!formatter.startsList(plainContent, position)) return
            ensureRichText()
        }
        const caret = formatter.autoList(contentEditor.textDocument, contentEditor.cursorPosition)
        if (caret < 0) return
        contentEditor.cursorPosition = caret
        markContentEdited()
    }

    // Bulleted ("bullet") or numbered ("number") lists for the selected lines,
    // or the caret's line; the same button takes them out of the list again.
    function listActive(kind) {
        // Reading text keeps the button state in step with edits.
        if (!isRichText || !contentEditor.text.length) return false
        return formatter.listActive(contentEditor.textDocument, contentEditor.selectionStart, contentEditor.selectionEnd, kind)
    }

    function toggleList(kind) {
        contentEditor.forceActiveFocus()
        ensureRichText()
        formatter.toggleList(contentEditor.textDocument, contentEditor.selectionStart, contentEditor.selectionEnd, kind)
        markContentEdited()
    }

    // Code blocks: a line of ``` then Enter starts one, and the same line in
    // a block ends it; the toolbar button turns selected lines into code.
    readonly property var fencePattern: /^\s*```[\w+#.-]*\s*$/

    function codeFence() {
        const position = contentEditor.cursorPosition
        const text = plainContent
        const lineStart = text.lastIndexOf("\n", position - 1) + 1
        let lineEnd = text.indexOf("\n", position)
        if (lineEnd < 0) lineEnd = text.length
        if (!fencePattern.test(text.substring(lineStart, lineEnd))) return false
        ensureRichText()
        const caret = formatter.codeFence(contentEditor.textDocument, contentEditor.cursorPosition)
        if (caret < 0) return false
        contentEditor.cursorPosition = caret
        typingFont(formatter.codeActive(contentEditor.textDocument, caret, caret))
        markContentEdited()
        return true
    }

    // Enter on an empty last line of a code block ends the block.
    function leaveCodeBlock() {
        if (!isRichText || hasTextSelection) return false
        if (!formatter.endEmptyCodeLine(contentEditor.textDocument, contentEditor.cursorPosition)) return false
        typingFont(false)
        markContentEdited()
        return true
    }

    // Down on the last line, or a click below the text, opens a plain line
    // after a code block that ends the note; otherwise there is none to reach.
    function openLineAfterCode() {
        if (!isRichText) return false
        const caret = formatter.lineAfterCode(contentEditor.textDocument)
        if (caret < 0) return false
        contentEditor.cursorPosition = caret
        typingFont(false)
        markContentEdited()
        return true
    }

    // The editor keeps the format for the next typed character with its own
    // caret, so a change to the paragraph alone would not reach new text.
    function typingFont(code) {
        const selection = contentEditor.cursorSelection
        if (!selection) return
        const font = selection.font
        font.family = code ? "monospace" : editorFontFamily
        font.fixedPitch = code
        font.strikeout = false
        selection.font = font
    }

    // Boxes behind code blocks, in editor coordinates; see codeBlocks().
    property var codeBoxes: []

    function updateCodeBoxes() {
        const boxes = []
        const runs = isRichText ? formatter.codeBlocks(contentEditor.textDocument) : []
        for (let i = 0; i < runs.length; ++i) {
            const top = contentEditor.positionToRectangle(runs[i].start)
            const bottom = contentEditor.positionToRectangle(runs[i].end)
            boxes.push({ y: top.y - 4, height: bottom.y + bottom.height - top.y + 8,
                start: runs[i].start, end: runs[i].end })
        }
        codeBoxes = boxes
    }

    function codeActive() {
        // Reading text keeps the button state in step with edits.
        if (!isRichText || !contentEditor.text.length) return false
        return formatter.codeActive(contentEditor.textDocument, contentEditor.selectionStart, contentEditor.selectionEnd)
    }

    function toggleCode() {
        contentEditor.forceActiveFocus()
        ensureRichText()
        formatter.toggleCode(contentEditor.textDocument, contentEditor.selectionStart, contentEditor.selectionEnd)
        typingFont(formatter.codeActive(contentEditor.textDocument, contentEditor.cursorPosition, contentEditor.cursorPosition))
        markContentEdited()
    }

    // ---- Checklists, indentation, alignment -------------------------------

    // Checkboxes drawn over checklist items, in editor coordinates. Qt only
    // draws a character for them, which is small and hard to hit.
    property var checkBoxes: []
    // True while a key that deletes text is being handled.
    property bool deleting: false

    function updateCheckBoxes() {
        const boxes = []
        const items = isRichText ? formatter.checkBoxes(contentEditor.textDocument) : []
        for (let i = 0; i < items.length; ++i) {
            const line = contentEditor.positionToRectangle(items[i].position)
            boxes.push({ x: line.x, y: line.y, height: line.height,
                position: items[i].position, checked: items[i].checked })
        }
        checkBoxes = boxes
    }

    function toggleCheck(position) {
        if (!formatter.toggleCheck(contentEditor.textDocument, position)) return false
        markContentEdited()
        Qt.callLater(updateCheckBoxes)
        return true
    }

    function indent(delta) {
        if (!isRichText) return false
        if (!formatter.indentList(contentEditor.textDocument, contentEditor.selectionStart, contentEditor.selectionEnd, delta)) return false
        markContentEdited()
        return true
    }

    // Enter on an empty sub-item moves it up a level rather than ending the
    // whole list, as in most editors.
    function leaveEmptySubItem() {
        if (!isRichText || hasTextSelection) return false
        const position = contentEditor.cursorPosition
        if (formatter.listLevel(contentEditor.textDocument, position) < 2) return false
        const lineStart = plainContent.lastIndexOf("\n", position - 1) + 1
        let lineEnd = plainContent.indexOf("\n", position)
        if (lineEnd < 0) lineEnd = plainContent.length
        if (lineEnd > lineStart) return false
        return indent(-1)
    }

    function alignment() {
        // Reading text keeps menus in step with edits.
        if (!isRichText || !contentEditor.text.length) return "left"
        return formatter.alignmentAt(contentEditor.textDocument, contentEditor.cursorPosition)
    }

    function align(value) {
        contentEditor.forceActiveFocus()
        ensureRichText()
        formatter.setAlignment(contentEditor.textDocument, contentEditor.selectionStart, contentEditor.selectionEnd, value)
        markContentEdited()
    }

    // Words and characters in the note, or in the selection when there is one.
    // Images (U+FFFC) are neither.
    function textStats() {
        const text = (hasTextSelection
            ? contentEditor.getText(contentEditor.selectionStart, contentEditor.selectionEnd)
            : plainContent).replace(/\ufffc/g, "")
        const words = text.split(/\s+/).filter(function(word) { return word.length > 0 }).length
        return { words: words, characters: text.replace(/\n/g, "").length }
    }

    // ---- File attachments -------------------------------------------------

    // The note's attached files (inline images are not listed here).
    property var attachments: []

    function refreshAttachments() {
        try {
            attachments = backend.ready ? JSON.parse(backend.attachmentsJson()) : []
        } catch (error) {
            attachments = []
        }
    }

    function attachFiles(urls) {
        let added = 0
        for (let i = 0; i < urls.length; ++i) {
            if (backend.attachFile(urls[i].toString())) ++added
        }
        refreshAttachments()
        return added
    }

    function formatSize(bytes) {
        if (bytes < 1024) return qsTr("%1 B").arg(bytes)
        if (bytes < 1024 * 1024) return qsTr("%1 KB").arg((bytes / 1024).toFixed(bytes < 10240 ? 1 : 0))
        return qsTr("%1 MB").arg((bytes / 1048576).toFixed(1))
    }

    function openAttachment(attachment) {
        // The core refuses anything that could run as a program.
        const url = backend.attachmentOpenUrl(attachment.id)
        if (url.length > 0) Qt.openUrlExternally(url)
    }

    function saveAttachment(attachment) {
        saveImageDialog.source = attachment.url
        saveImageDialog.nameFilters = [qsTr("All files (*)")]
        saveImageDialog.selectedFile = saveImageDialog.currentFolder + "/" + encodeURIComponent(attachment.name)
        saveImageDialog.open()
    }

    // ---- Pasting images ----------------------------------------------------

    // Ctrl+V with a picture or copied image files on the clipboard adds them
    // as images; anything else pastes as usual.
    function pasteImages() {
        const files = backend.clipboardFileUrls().split("\n").filter(function(url) { return isImageUrl(url) })
        if (files.length > 0) return insertImages(files, contentEditor.selectionStart) > 0
        const stored = backend.pasteClipboardImage()
        if (!stored || stored.length === 0) return false
        insertStoredImage(stored, contentEditor.selectionStart)
        return true
    }

    // ---- Find and replace ---------------------------------------------------

    property bool findOpen: false
    property var findMatches: []
    property int findIndex: -1

    function openFind(replace) {
        if (collapsed) toggleCollapsed()
        findOpen = true
        findBar.replaceShown = replace || findBar.replaceShown
        if (hasTextSelection) findBar.query = contentEditor.getText(contentEditor.selectionStart, contentEditor.selectionEnd).split("\n")[0]
        findBar.focusQuery()
        runFind(0)
    }

    function closeFind() {
        findOpen = false
        findMatches = []
        findIndex = -1
        contentEditor.forceActiveFocus()
    }

    // Recomputes matches and shows the one at or after the caret (offset 0),
    // or the next (1) or previous (-1) one.
    function runFind(offset) {
        if (!findOpen) return
        const matches = findBar.query.length ? formatter.findAll(contentEditor.textDocument, findBar.query, findBar.caseSensitive) : []
        findMatches = matches
        if (!matches.length) {
            findIndex = -1
            return
        }
        let index
        if (offset === 0 || findIndex < 0) {
            const from = offset === 0 ? contentEditor.selectionStart : contentEditor.selectionEnd
            index = matches.findIndex(function(match) { return match.start >= from })
            if (index < 0) index = 0
        } else {
            index = (findIndex + offset + matches.length) % matches.length
        }
        showMatch(index)
    }

    function showMatch(index) {
        findIndex = index
        const match = findMatches[index]
        contentEditor.select(match.start, match.end)
        const rect = contentEditor.positionToRectangle(match.start)
        const flick = contentScroll.contentItem
        if (rect.y < flick.contentY || rect.y + rect.height > flick.contentY + contentScroll.height)
            flick.contentY = Math.max(0, Math.min(rect.y - contentScroll.height / 3, contentEditor.height - contentScroll.height))
    }

    function replaceCurrent() {
        if (findIndex < 0) return
        const match = findMatches[findIndex]
        ensureRichText()
        formatter.replaceRange(contentEditor.textDocument, match.start, match.end, findBar.replacement)
        contentEditor.cursorPosition = match.start + findBar.replacement.length
        markContentEdited()
        findIndex = -1
        runFind(0)
    }

    function replaceAll() {
        if (!findBar.query.length) return 0
        ensureRichText()
        const count = formatter.replaceAll(contentEditor.textDocument, findBar.query, findBar.replacement, findBar.caseSensitive)
        markContentEdited()
        findIndex = -1
        runFind(0)
        findBar.status = qsTr("Replaced %n", "", count)
        return count
    }

    // ---- Tags -------------------------------------------------------------

    function addTags(text) {
        const tags = []
        for (let i = 0; i < backend.tags.length; ++i) tags.push(backend.tags[i])
        const lower = tags.map(function(tag) { return tag.toLowerCase() })
        let changed = false
        for (let part of text.split(",")) {
            part = part.trim().replace(/^#+/, "").trim()
            if (part.length === 0 || lower.indexOf(part.toLowerCase()) >= 0) continue
            tags.push(part)
            lower.push(part.toLowerCase())
            changed = true
        }
        if (!changed) return
        backend.setTags(tags.join(", "))
        autosave.restart()
    }

    function removeTag(index) {
        const tags = []
        for (let i = 0; i < backend.tags.length; ++i) if (i !== index) tags.push(backend.tags[i])
        backend.setTags(tags.join(", "))
        autosave.restart()
    }

    // Opens a clicked link in the desktop's browser or mail client. Note
    // content is untrusted, so the core decides which links may open at all.
    function openLink(link) {
        linkClicked(link)
        const url = platformInfo.externalUrl(link)
        if (url.length > 0) Qt.openUrlExternally(url)
    }

    function requestDeleteNote() {
        showDialog(deleteDialog)
    }

    function applyTextColor(colorHex, isDefault) {
        if (!prepareSelection()) return
        formatter.color(contentEditor.textDocument, contentEditor.selectionStart, contentEditor.selectionEnd, colorHex, isDefault)
        markContentEdited()
    }

    function toggleHeading(level) {
        if (!prepareSelection()) return
        // Heading presets apply to precisely the selected text, including a
        // partial line, without replacing paragraphs or adjacent formatting.
        const size = Math.round(noteFontSize * (level === 1 ? 2 : 1.5))
        const active = formatter.sizeActive(contentEditor.textDocument, contentEditor.selectionStart, contentEditor.selectionEnd, size)
        formatter.heading(contentEditor.textDocument, contentEditor.selectionStart, contentEditor.selectionEnd,
            active ? noteFontSize : size, !active)
        markContentEdited()
    }

    function inlineStyleActive(tag) {
        // Reading text makes toolbar state follow format changes as well as selection.
        if (!contentEditor.text.length) return false
        return formatter.styleActive(contentEditor.textDocument, contentEditor.selectionStart, contentEditor.selectionEnd, tag)
    }

    function toggleInlineStyle(tag) {
        if (!prepareSelection()) return
        formatter.toggleStyle(contentEditor.textDocument, contentEditor.selectionStart, contentEditor.selectionEnd, tag)
        markContentEdited()
    }

    // Editor length at the last text change, to tell how much was typed.
    property int typedLength: 0

    // Typing at the end of a link continues the text, not the link.
    function keepTypingOutOfLinks(grown) {
        if (hasTextSelection) return
        const end = contentEditor.cursorPosition
        if (formatter.unlinkTyped(contentEditor.textDocument, end - grown, end)) {
            markContentEdited()
        }
    }

    // The text a link goes on: the selection, else the link at the caret.
    function linkTarget() {
        if (hasTextSelection) return {start: contentEditor.selectionStart, end: contentEditor.selectionEnd}
        if (!isRichText) return null
        for (const position of [contentEditor.cursorPosition, contentEditor.cursorPosition - 1]) {
            const range = formatter.linkRange(contentEditor.textDocument, position)
            if (range.start !== undefined) return range
        }
        return null
    }

    function editLink() {
        const range = linkTarget()
        if (!range) return
        linkDialog.start = range.start
        linkDialog.end = range.end
        linkDialog.address = isRichText ? formatter.anchorAt(contentEditor.textDocument, range.start) : ""
        showDialog(linkDialog)
    }

    // Links start..end to an address; an empty address removes the link.
    // Whether it may open is decided only when clicked (see openLink).
    function setLink(start, end, address) {
        let href = address.trim()
        if (href.length > 0 && !/^[a-z][a-z0-9+.-]*:/i.test(href)) href = "https://" + href
        contentEditor.select(start, end)
        if (!prepareSelection()) return
        formatter.setLink(contentEditor.textDocument, contentEditor.selectionStart, contentEditor.selectionEnd, href, theme.link)
        markContentEdited()
    }

    Shortcut {
        sequence: noteWindow.keys.bold || "Ctrl+B"
        enabled: contentEditor.activeFocus && noteWindow.hasTextSelection
        onActivated: noteWindow.toggleInlineStyle("b")
    }
    Shortcut {
        sequence: noteWindow.keys.italic || "Ctrl+I"
        enabled: contentEditor.activeFocus && noteWindow.hasTextSelection
        onActivated: noteWindow.toggleInlineStyle("i")
    }
    Shortcut {
        sequence: noteWindow.keys.underline || "Ctrl+U"
        enabled: contentEditor.activeFocus && noteWindow.hasTextSelection
        onActivated: noteWindow.toggleInlineStyle("u")
    }
    // Ticks the checklist item at the caret.
    Shortcut {
        sequence: noteWindow.keys.toggle_check || "Ctrl+Return"
        enabled: contentEditor.activeFocus
        onActivated: noteWindow.toggleCheck(contentEditor.cursorPosition)
    }
    Shortcut {
        sequence: noteWindow.keys.checklist || "Ctrl+Shift+9"
        enabled: contentEditor.activeFocus
        onActivated: noteWindow.toggleList("check")
    }
    Shortcut {
        sequence: noteWindow.keys.find || "Ctrl+F"
        context: Qt.WindowShortcut
        onActivated: noteWindow.openFind(false)
    }
    Shortcut {
        sequence: noteWindow.keys.replace || "Ctrl+H"
        context: Qt.WindowShortcut
        onActivated: noteWindow.openFind(true)
    }
    Shortcut {
        sequence: noteWindow.keys.align_left || "Ctrl+Shift+L"
        enabled: contentEditor.activeFocus
        onActivated: noteWindow.align("left")
    }
    Shortcut {
        sequence: noteWindow.keys.align_center || "Ctrl+Shift+E"
        enabled: contentEditor.activeFocus
        onActivated: noteWindow.align("center")
    }
    Shortcut {
        sequence: noteWindow.keys.align_right || "Ctrl+Shift+R"
        enabled: contentEditor.activeFocus
        onActivated: noteWindow.align("right")
    }
    Shortcut {
        sequence: noteWindow.keys.align_justify || "Ctrl+Shift+J"
        enabled: contentEditor.activeFocus
        onActivated: noteWindow.align("justify")
    }
    Shortcut {
        sequence: noteWindow.keys.bullet_list || "Ctrl+Shift+8"
        enabled: contentEditor.activeFocus
        onActivated: noteWindow.toggleList("bullet")
    }
    Shortcut {
        sequence: noteWindow.keys.numbered_list || "Ctrl+Shift+7"
        enabled: contentEditor.activeFocus
        onActivated: noteWindow.toggleList("number")
    }
    Shortcut {
        sequence: noteWindow.keys.heading1 || "Ctrl+1"
        enabled: contentEditor.activeFocus && noteWindow.hasTextSelection
        onActivated: noteWindow.toggleHeading(1)
    }
    Shortcut {
        sequence: noteWindow.keys.heading2 || "Ctrl+2"
        enabled: contentEditor.activeFocus && noteWindow.hasTextSelection
        onActivated: noteWindow.toggleHeading(2)
    }

    FileDialog {
        id: imageDialog
        title: qsTr("Insert Images or GIFs")
        fileMode: FileDialog.OpenFiles
        currentFolder: backend.picturesFolder()
        nameFilters: [
            qsTr("Images and GIFs (*.png *.jpg *.jpeg *.gif *.webp *.bmp *.svg)"),
            qsTr("Animated GIFs (*.gif)")
        ]
        onAccepted: {
            const urls = []
            for (let i = 0; i < selectedFiles.length; ++i) urls.push(selectedFiles[i])
            if (urls.length > 0) currentFolder = urls[0].toString().replace(/\/[^\/]*$/, "")
            noteWindow.insertImages(urls, contentEditor.cursorPosition)
        }
    }

    FileDialog {
        id: saveImageDialog
        property string source: ""
        title: qsTr("Save Image")
        fileMode: FileDialog.SaveFile
        currentFolder: backend.picturesFolder()
        onAccepted: {
            backend.saveImageAs(source, selectedFile.toString())
            currentFolder = selectedFile.toString().replace(/\/[^\/]*$/, "")
        }
    }

    FileDialog {
        id: attachDialog
        title: qsTr("Attach Files")
        fileMode: FileDialog.OpenFiles
        currentFolder: backend.documentsFolder()
        onAccepted: {
            const urls = []
            for (let i = 0; i < selectedFiles.length; ++i) urls.push(selectedFiles[i])
            noteWindow.attachFiles(urls)
        }
    }

    Menu {
        id: attachmentMenu
        property var attachment: ({})
        MenuItem {
            text: attachmentMenu.attachment.openable ? qsTr("Open") : qsTr("Open (not allowed for programs and scripts)")
            enabled: !!attachmentMenu.attachment.openable
            onTriggered: noteWindow.openAttachment(attachmentMenu.attachment)
        }
        MenuItem {
            text: qsTr("Save As…")
            onTriggered: noteWindow.saveAttachment(attachmentMenu.attachment)
        }
        MenuSeparator {}
        MenuItem {
            text: qsTr("Remove…")
            onTriggered: {
                removeAttachmentDialog.attachment = attachmentMenu.attachment
                noteWindow.showDialog(removeAttachmentDialog)
            }
        }
    }

    UI.ImagePreview {
        id: imagePreview
        theme: noteWindow.theme
    }

    function previewSelectedImage() {
        if (selectedImage < 0) return
        const source = formatter.imageAt(contentEditor.textDocument, selectedImage).name
        if (source) imagePreview.show(source, backend.imageFileName(source))
    }

    function copySelectedImage() {
        if (selectedImage < 0) return false
        const source = formatter.imageAt(contentEditor.textDocument, selectedImage).name
        return !!source && backend.copyImage(source)
    }

    Menu {
        id: imageMenu
        MenuItem {
            objectName: "copyImageItem"
            text: qsTr("Copy Image")
            onTriggered: noteWindow.copySelectedImage()
        }
        MenuItem {
            text: qsTr("View Full Size")
            onTriggered: noteWindow.previewSelectedImage()
        }
        MenuSeparator {}
        MenuItem {
            text: qsTr("Align Left")
            onTriggered: noteWindow.align("left")
        }
        MenuItem {
            text: qsTr("Align Center")
            onTriggered: noteWindow.align("center")
        }
        MenuItem {
            text: qsTr("Align Right")
            onTriggered: noteWindow.align("right")
        }
        MenuSeparator {}
        MenuItem {
            objectName: "saveImageItem"
            text: qsTr("Save Image As…")
            onTriggered: noteWindow.saveSelectedImage()
        }
        MenuItem {
            text: qsTr("Remove Image")
            onTriggered: {
                if (noteWindow.selectedImage < 0) return
                contentEditor.remove(noteWindow.selectedImage, noteWindow.selectedImage + 1)
            }
        }
    }

    UI.ReminderEditor {
        id: reminderEditor
        theme: noteWindow.theme
        onSaveRequested: function(seconds, recurrence) {
            if (backend.setNoteReminder(noteWindow.noteId, seconds, recurrence)) {
                noteWindow.refreshReminder()
                // The library lists reminders; saved() makes it reload.
                noteWindow.saved()
            }
        }
        onRemoveRequested: {
            if (backend.clearNoteReminder(noteWindow.noteId)) {
                noteWindow.refreshReminder()
                noteWindow.saved()
            }
        }
    }

    StickyNoteSettingsModal {
        id: settingsModal
        noteWindow: noteWindow
        backend: backend
        theme: noteWindow.theme
    }

    ColumnLayout {
        anchors.fill: parent
        anchors.margins: 12
        anchors.topMargin: noteWindow.height < 240 ? 4 : 12
        anchors.bottomMargin: noteWindow.height < 240 ? 6 : 12
        spacing: noteWindow.height < 240 ? 4 : 8
        visible: !noteWindow.collapsed
        clip: true

        Rectangle {
            visible: backend.errorMessage.length > 0 || backend.windowError.length > 0
            Layout.fillWidth: true
            implicitHeight: noteErrorRow.implicitHeight + 10
            radius: theme.radiusSm
            color: theme.dangerSubtle
            border.width: 1
            border.color: theme.danger

            RowLayout {
                id: noteErrorRow
                anchors.fill: parent
                anchors.margins: 5
                spacing: 6
                Label {
                    text: backend.errorMessage || backend.windowError
                    textFormat: Text.PlainText
                    wrapMode: Text.WordWrap
                    font.pixelSize: 11
                    Layout.fillWidth: true
                    color: theme.danger
                    Accessible.role: Accessible.AlertMessage
                }
                UI.StyledButton {
                    visible: backend.errorMessage.length > 0 && backend.dirty
                    text: qsTr("Retry")
                    theme: noteWindow.theme
                    variant: "ghost"
                    font.pixelSize: 11
                    implicitHeight: 22
                    padding: 2
                    leftPadding: 6
                    rightPadding: 6
                    focusPolicy: Qt.NoFocus
                    onClicked: noteWindow.flush()
                }
                UI.StyledButton {
                    visible: backend.errorMessage.length > 0
                    text: qsTr("Reload")
                    theme: noteWindow.theme
                    variant: "ghost"
                    font.pixelSize: 11
                    implicitHeight: 22
                    padding: 2
                    leftPadding: 6
                    rightPadding: 6
                    focusPolicy: Qt.NoFocus
                    onClicked: noteWindow.showDialog(reloadDialog)
                }
            }
        }

        TextField {
            id: titleEditor
            Layout.preferredHeight: 28
            objectName: "titleEditor"
            visible: !noteWindow.collapsed
            Layout.fillWidth: true
            placeholderText: qsTr("Title")
            Accessible.name: qsTr("Note title")
            selectByMouse: true
            font.pixelSize: 15
            font.weight: Font.DemiBold
            color: theme.noteText
            placeholderTextColor: theme.noteTextSecondary
            selectionColor: theme.accent
            selectedTextColor: theme.accentText
            background: Rectangle {
                color: "transparent"
                border.width: titleEditor.activeFocus ? 1 : 0
                border.color: theme.border
                radius: theme.radiusSm
            }
            onTextChanged: noteWindow.syncTitle()
            onTextEdited: noteWindow.syncTitle()
        }

        RowLayout {
            visible: !noteWindow.collapsed
            Layout.fillWidth: true
            spacing: 6

            // Tags as removable chips; typing a tag and pressing Enter (or a
            // comma) adds it, Backspace in the empty field removes the last.
            Flow {
                id: tagFlow
                objectName: "tagFlow"
                Layout.fillWidth: true
                Layout.minimumWidth: 0
                Layout.preferredHeight: implicitHeight
                Layout.alignment: Qt.AlignVCenter
                spacing: 4

                Repeater {
                    model: backend.tags
                    delegate: Rectangle {
                        id: chip
                        required property string modelData
                        required property int index
                        height: 22
                        width: Math.min(chipRow.implicitWidth + 12, tagFlow.width)
                        radius: height / 2
                        color: theme.isDark ? Qt.rgba(1, 1, 1, 0.1) : Qt.rgba(0, 0, 0, 0.07)
                        border.width: 1
                        border.color: theme.isDark ? Qt.rgba(1, 1, 1, 0.12) : Qt.rgba(0, 0, 0, 0.08)

                        RowLayout {
                            id: chipRow
                            anchors.fill: parent
                            anchors.leftMargin: 8
                            anchors.rightMargin: 4
                            spacing: 2
                            Label {
                                text: "#" + chip.modelData
                                textFormat: Text.PlainText
                                elide: Text.ElideRight
                                font.pixelSize: 11
                                font.weight: Font.Medium
                                color: theme.noteText
                                Layout.fillWidth: true
                                Layout.maximumWidth: tagFlow.width - 34
                            }
                            Rectangle {
                                implicitWidth: 16
                                implicitHeight: 16
                                radius: 8
                                color: removeArea.containsMouse ? (theme.isDark ? Qt.rgba(1, 1, 1, 0.15) : Qt.rgba(0, 0, 0, 0.1)) : "transparent"
                                UI.AppIcon {
                                    anchors.centerIn: parent
                                    name: "x"
                                    size: 10
                                    color: theme.noteTextSecondary
                                }
                                MouseArea {
                                    id: removeArea
                                    anchors.fill: parent
                                    hoverEnabled: true
                                    cursorShape: Qt.PointingHandCursor
                                    Accessible.role: Accessible.Button
                                    Accessible.name: qsTr("Remove tag %1").arg(chip.modelData)
                                    onClicked: noteWindow.removeTag(chip.index)
                                }
                            }
                        }
                    }
                }

                TextField {
                    id: tagsEditor
                    objectName: "tagInput"
                    height: 22
                    // Wide enough for its hint while empty, then for what is typed.
                    width: Math.min(tagFlow.width, Math.max(90, (length ? contentWidth : tagHint.advanceWidth) + leftPadding + rightPadding + 8))
                    TextMetrics { id: tagHint; font: tagsEditor.font; text: tagsEditor.placeholderText }
                    topPadding: 2
                    bottomPadding: 2
                    leftPadding: 6
                    rightPadding: 6
                    placeholderText: backend.tags.length > 0 ? qsTr("Add tag") : qsTr("Add tags, press Enter")
                    Accessible.name: qsTr("Add a tag")
                    selectByMouse: true
                    font.pixelSize: 11
                    color: theme.noteText
                    placeholderTextColor: theme.noteTextSecondary
                    background: Rectangle {
                        color: "transparent"
                        radius: height / 2
                        border.width: tagsEditor.activeFocus ? 1 : 0
                        border.color: theme.border
                    }
                    onTextEdited: {
                        if (text.indexOf(",") >= 0) {
                            noteWindow.addTags(text)
                            text = ""
                        }
                    }
                    onAccepted: {
                        noteWindow.addTags(text)
                        text = ""
                    }
                    onEditingFinished: {
                        if (text.trim().length > 0) {
                            noteWindow.addTags(text)
                            text = ""
                        }
                    }
                    Keys.onPressed: function(event) {
                        if (event.key === Qt.Key_Backspace && text.length === 0 && backend.tags.length > 0) {
                            noteWindow.removeTag(backend.tags.length - 1)
                            event.accepted = true
                        }
                    }
                }
            }

            UI.StyledButton {
                text: {
                    if (backend.priority === 3) return qsTr("High")
                    if (backend.priority === 2) return qsTr("Med")
                    if (backend.priority === 1) return qsTr("Low")
                    return qsTr("Priority")
                }
                theme: noteWindow.theme
                variant: backend.priority > 0 ? "accent" : "ghost"
                Layout.alignment: Qt.AlignTop
                implicitHeight: 24
                padding: 2
                leftPadding: 6
                rightPadding: 6
                onClicked: {
                    const next = (backend.priority + 1) % 4
                    backend.setPriority(next)
                    autosave.restart()
                }
            }
        }

        // Formatting & Media Toolbar
        Rectangle {
            id: formatToolbar
            objectName: "formatToolbar"
            Layout.fillWidth: true
            Layout.minimumHeight: 32
            Layout.preferredHeight: 32
            radius: height / 2
            color: theme.isDark ? Qt.rgba(1, 1, 1, 0.05) : Qt.rgba(0, 0, 0, 0.04)
            border.width: 1
            border.color: theme.isDark ? Qt.rgba(1, 1, 1, 0.08) : Qt.rgba(0, 0, 0, 0.06)

            RowLayout {
                anchors.fill: parent
                anchors.leftMargin: 4
                anchors.rightMargin: 4
                spacing: 2

                // H1
                UI.StyledButton {
                    objectName: "heading1Button"
                    enabled: noteWindow.hasTextSelection
                    iconName: "heading-1"
                    iconSize: 14
                    theme: noteWindow.theme
                    variant: "ghost"
                    implicitWidth: 24
                    implicitHeight: 24
                    focusPolicy: Qt.NoFocus
                    padding: 0
                    leftPadding: 0
                    rightPadding: 0
                    Layout.alignment: Qt.AlignVCenter
                    ToolTip.visible: hovered
                    ToolTip.text: qsTr("Heading 1 (%1)").arg(noteWindow.shortcutText("heading1", "Ctrl+1"))
                    onClicked: noteWindow.toggleHeading(1)
                }

                // H2
                UI.StyledButton {
                    objectName: "heading2Button"
                    enabled: noteWindow.hasTextSelection
                    iconName: "heading-2"
                    iconSize: 14
                    theme: noteWindow.theme
                    variant: "ghost"
                    implicitWidth: 24
                    implicitHeight: 24
                    focusPolicy: Qt.NoFocus
                    padding: 0
                    leftPadding: 0
                    rightPadding: 0
                    Layout.alignment: Qt.AlignVCenter
                    ToolTip.visible: hovered
                    ToolTip.text: qsTr("Heading 2 (%1)").arg(noteWindow.shortcutText("heading2", "Ctrl+2"))
                    onClicked: noteWindow.toggleHeading(2)
                }

                Rectangle {
                    implicitWidth: 1
                    implicitHeight: 14
                    color: theme.border
                    Layout.alignment: Qt.AlignVCenter
                }

                // Bold
                UI.StyledButton {
                    objectName: "boldButton"
                    enabled: noteWindow.hasTextSelection
                    iconName: "bold"
                    iconSize: 13
                    theme: noteWindow.theme
                    variant: noteWindow.inlineStyleActive("b") ? "accent" : "ghost"
                    implicitWidth: 24
                    implicitHeight: 24
                    focusPolicy: Qt.NoFocus
                    padding: 0
                    leftPadding: 0
                    rightPadding: 0
                    Layout.alignment: Qt.AlignVCenter
                    ToolTip.visible: hovered
                    ToolTip.text: qsTr("Bold (%1)").arg(noteWindow.shortcutText("bold", "Ctrl+B"))
                    onClicked: noteWindow.toggleInlineStyle("b")
                }

                // Italic
                UI.StyledButton {
                    objectName: "italicButton"
                    enabled: noteWindow.hasTextSelection
                    iconName: "italic"
                    iconSize: 13
                    theme: noteWindow.theme
                    variant: noteWindow.inlineStyleActive("i") ? "accent" : "ghost"
                    implicitWidth: 24
                    implicitHeight: 24
                    focusPolicy: Qt.NoFocus
                    padding: 0
                    leftPadding: 0
                    rightPadding: 0
                    Layout.alignment: Qt.AlignVCenter
                    ToolTip.visible: hovered
                    ToolTip.text: qsTr("Italic (%1)").arg(noteWindow.shortcutText("italic", "Ctrl+I"))
                    onClicked: noteWindow.toggleInlineStyle("i")
                }

                // Underline
                UI.StyledButton {
                    objectName: "underlineButton"
                    enabled: noteWindow.hasTextSelection
                    iconName: "underline"
                    iconSize: 13
                    theme: noteWindow.theme
                    variant: noteWindow.inlineStyleActive("u") ? "accent" : "ghost"
                    implicitWidth: 24
                    implicitHeight: 24
                    focusPolicy: Qt.NoFocus
                    padding: 0
                    leftPadding: 0
                    rightPadding: 0
                    Layout.alignment: Qt.AlignVCenter
                    ToolTip.visible: hovered
                    ToolTip.text: qsTr("Underline (%1)").arg(noteWindow.shortcutText("underline", "Ctrl+U"))
                    onClicked: noteWindow.toggleInlineStyle("u")
                }

                Rectangle {
                    implicitWidth: 1
                    implicitHeight: 14
                    color: theme.border
                    Layout.alignment: Qt.AlignVCenter
                }

                // Lists. Hidden on a narrow note, where the toolbar would
                // overflow; the shortcuts and typing "- " or "1. " still work.
                UI.StyledButton {
                    objectName: "bulletListButton"
                    visible: formatToolbar.width >= 300
                    iconName: "list"
                    iconSize: 14
                    theme: noteWindow.theme
                    variant: noteWindow.listActive("bullet") ? "accent" : "ghost"
                    implicitWidth: 24
                    implicitHeight: 24
                    focusPolicy: Qt.NoFocus
                    padding: 0
                    leftPadding: 0
                    rightPadding: 0
                    Layout.alignment: Qt.AlignVCenter
                    ToolTip.visible: hovered
                    ToolTip.text: qsTr("Bulleted list (%1) — or type \"- \"").arg(noteWindow.shortcutText("bullet_list", "Ctrl+Shift+8"))
                    onClicked: noteWindow.toggleList("bullet")
                }
                UI.StyledButton {
                    objectName: "numberedListButton"
                    visible: formatToolbar.width >= 300
                    iconName: "list-ordered"
                    iconSize: 14
                    theme: noteWindow.theme
                    variant: noteWindow.listActive("number") ? "accent" : "ghost"
                    implicitWidth: 24
                    implicitHeight: 24
                    focusPolicy: Qt.NoFocus
                    padding: 0
                    leftPadding: 0
                    rightPadding: 0
                    Layout.alignment: Qt.AlignVCenter
                    ToolTip.visible: hovered
                    ToolTip.text: qsTr("Numbered list (%1) — or type \"1. \"").arg(noteWindow.shortcutText("numbered_list", "Ctrl+Shift+7"))
                    onClicked: noteWindow.toggleList("number")
                }
                UI.StyledButton {
                    objectName: "checklistButton"
                    visible: formatToolbar.width >= 300
                    iconName: "check-square"
                    iconSize: 14
                    theme: noteWindow.theme
                    variant: noteWindow.listActive("check") ? "accent" : "ghost"
                    implicitWidth: 24
                    implicitHeight: 24
                    focusPolicy: Qt.NoFocus
                    padding: 0
                    leftPadding: 0
                    rightPadding: 0
                    Layout.alignment: Qt.AlignVCenter
                    ToolTip.visible: hovered
                    ToolTip.text: qsTr("Checklist (%1) — or type \"[ ] \". Tab makes a sub-item.").arg(noteWindow.shortcutText("checklist", "Ctrl+Shift+9"))
                    onClicked: noteWindow.toggleList("check")
                }

                UI.StyledButton {
                    objectName: "codeBlockButton"
                    visible: formatToolbar.width >= 300
                    iconName: "code"
                    iconSize: 14
                    theme: noteWindow.theme
                    variant: noteWindow.codeActive() ? "accent" : "ghost"
                    implicitWidth: 24
                    implicitHeight: 24
                    focusPolicy: Qt.NoFocus
                    padding: 0
                    leftPadding: 0
                    rightPadding: 0
                    Layout.alignment: Qt.AlignVCenter
                    ToolTip.visible: hovered
                    ToolTip.text: qsTr("Code block — or type ``` and press Enter")
                    onClicked: noteWindow.toggleCode()
                }

                Rectangle {
                    visible: formatToolbar.width >= 300
                    implicitWidth: 1
                    implicitHeight: 14
                    color: theme.border
                    Layout.alignment: Qt.AlignVCenter
                }

                // Text Color Dropper
                UI.StyledButton {
                    id: textColorBtn
                    enabled: noteWindow.hasTextSelection
                    iconName: "droplet"
                    iconSize: 13
                    theme: noteWindow.theme
                    variant: textColorPopup.visible ? "accent" : "ghost"
                    implicitWidth: 24
                    implicitHeight: 24
                    focusPolicy: Qt.NoFocus
                    padding: 0
                    leftPadding: 0
                    rightPadding: 0
                    Layout.alignment: Qt.AlignVCenter
                    ToolTip.visible: hovered && !textColorPopup.visible
                    ToolTip.text: qsTr("Text Color")
                    onClicked: {
                        textColorPopup.open()
                    }

                    Popup {
                        id: textColorPopup
                        y: textColorBtn.height + 4
                        x: Math.min(0, formatToolbar.width - textColorBtn.x - width)
                        width: 196
                        height: 38
                        padding: 5
                        background: Rectangle {
                            radius: 8
                            color: theme.surfaceElevated
                            border.width: 1
                            border.color: theme.border
                        }

                        RowLayout {
                            anchors.fill: parent
                            spacing: 4

                            Repeater {
                                model: [
                                    { color: theme.noteText, name: qsTr("Default"), isDefault: true },
                                    { color: "#ef4444", name: qsTr("Red"), isDefault: false },
                                    { color: "#f97316", name: qsTr("Orange"), isDefault: false },
                                    { color: "#eab308", name: qsTr("Yellow"), isDefault: false },
                                    { color: "#22c55e", name: qsTr("Green"), isDefault: false },
                                    { color: "#06b6d4", name: qsTr("Cyan"), isDefault: false },
                                    { color: "#6366f1", name: qsTr("Indigo"), isDefault: false },
                                    { color: "#d946ef", name: qsTr("Fuchsia"), isDefault: false }
                                ]

                                delegate: Rectangle {
                                    id: colorSwatch
                                    required property var modelData
                                    width: 18
                                    height: 18
                                    radius: 9
                                    color: modelData.color
                                    border.width: modelData.isDefault ? 1.5 : 1
                                    border.color: modelData.isDefault ? noteWindow.theme.border : Qt.darker(modelData.color, 1.2)

                                    ToolTip.visible: colorSwatchArea.containsMouse
                                    ToolTip.text: modelData.name

                                    MouseArea {
                                        id: colorSwatchArea
                                        anchors.fill: parent
                                        hoverEnabled: true
                                        cursorShape: Qt.PointingHandCursor
                                        onClicked: {
                                            noteWindow.applyTextColor(colorSwatch.modelData.color, colorSwatch.modelData.isDefault)
                                            textColorPopup.close()
                                        }
                                    }
                                }
                            }
                        }
                    }
                }

                // Image / GIF Button
                UI.StyledButton {
                    objectName: "imageButton"
                    iconName: "image"
                    iconSize: 14
                    theme: noteWindow.theme
                    variant: "ghost"
                    implicitWidth: 24
                    implicitHeight: 24
                    focusPolicy: Qt.NoFocus
                    padding: 0
                    leftPadding: 0
                    rightPadding: 0
                    Layout.alignment: Qt.AlignVCenter
                    ToolTip.visible: hovered
                    ToolTip.text: qsTr("Insert images or GIFs — or drop them onto the note")
                    onClicked: imageDialog.open()
                }

                UI.StyledButton {
                    objectName: "attachButton"
                    iconName: "paperclip"
                    iconSize: 14
                    theme: noteWindow.theme
                    variant: "ghost"
                    implicitWidth: 24
                    implicitHeight: 24
                    focusPolicy: Qt.NoFocus
                    padding: 0
                    leftPadding: 0
                    rightPadding: 0
                    Layout.alignment: Qt.AlignVCenter
                    ToolTip.visible: hovered
                    ToolTip.text: qsTr("Attach files — or drop them onto the note")
                    onClicked: attachDialog.open()
                }

                Item { Layout.fillWidth: true }

                // Alignment, find and replace, and counts.
                UI.StyledButton {
                    id: moreButton
                    objectName: "moreButton"
                    iconName: "more"
                    iconSize: 14
                    theme: noteWindow.theme
                    variant: moreMenu.visible ? "accent" : "ghost"
                    implicitWidth: 24
                    implicitHeight: 24
                    focusPolicy: Qt.NoFocus
                    padding: 0
                    leftPadding: 0
                    rightPadding: 0
                    Layout.alignment: Qt.AlignVCenter
                    ToolTip.visible: hovered && !moreMenu.visible
                    ToolTip.text: qsTr("More: alignment, find and replace, word count")
                    onClicked: moreMenu.popup(moreButton, 0, moreButton.height)

                    Menu {
                        id: moreMenu
                        objectName: "moreMenu"
                        readonly property string current: noteWindow.alignment()
                        MenuItem {
                            text: qsTr("Align Left")
                            checkable: true
                            checked: moreMenu.current === "left"
                            onTriggered: noteWindow.align("left")
                        }
                        MenuItem {
                            text: qsTr("Align Center")
                            checkable: true
                            checked: moreMenu.current === "center"
                            onTriggered: noteWindow.align("center")
                        }
                        MenuItem {
                            text: qsTr("Align Right")
                            checkable: true
                            checked: moreMenu.current === "right"
                            onTriggered: noteWindow.align("right")
                        }
                        MenuItem {
                            text: qsTr("Justify")
                            checkable: true
                            checked: moreMenu.current === "justify"
                            onTriggered: noteWindow.align("justify")
                        }
                        MenuSeparator {}
                        MenuItem {
                            objectName: "subItemItem"
                            text: qsTr("Make Sub-item (Tab)")
                            enabled: noteWindow.isRichText
                                && formatter.listLevel(contentEditor.textDocument, contentEditor.cursorPosition) > 0
                            onTriggered: noteWindow.indent(1)
                        }
                        MenuItem {
                            text: qsTr("Move Up a Level (Shift+Tab)")
                            enabled: noteWindow.isRichText
                                && formatter.listLevel(contentEditor.textDocument, contentEditor.cursorPosition) > 0
                            onTriggered: noteWindow.indent(-1)
                        }
                        MenuSeparator {}
                        MenuItem {
                            objectName: "linkItem"
                            text: qsTr("Link…")
                            enabled: noteWindow.hasTextSelection || noteWindow.linkTarget() !== null
                            onTriggered: noteWindow.editLink()
                        }
                        MenuItem {
                            objectName: "lockNoteItem"
                            text: backend.isLocked ? qsTr("Remove Lock…") : qsTr("Lock with Password…")
                            onTriggered: noteWindow.lockRequested(noteWindow.noteId, !backend.isLocked)
                        }
                        MenuItem {
                            objectName: "attachFileItem"
                            text: qsTr("Attach File…")
                            onTriggered: attachDialog.open()
                        }
                        MenuSeparator {}
                        MenuItem {
                            text: qsTr("Find… (%1)").arg(noteWindow.shortcutText("find", "Ctrl+F"))
                            onTriggered: noteWindow.openFind(false)
                        }
                        MenuItem {
                            text: qsTr("Replace… (%1)").arg(noteWindow.shortcutText("replace", "Ctrl+H"))
                            onTriggered: noteWindow.openFind(true)
                        }
                        MenuSeparator {}
                        MenuItem {
                            objectName: "countItem"
                            enabled: false
                            text: {
                                const stats = noteWindow.textStats()
                                const words = qsTr("%n word(s)", "", stats.words)
                                const characters = qsTr("%n character(s)", "", stats.characters)
                                return (noteWindow.hasTextSelection ? qsTr("Selection: ") : "") + words + " · " + characters
                            }
                        }
                    }
                }
            }
        }

        ScrollView {
            id: contentScroll
            objectName: "contentScroll"
            contentWidth: availableWidth
            visible: !noteWindow.collapsed
            Layout.fillWidth: true
            Layout.fillHeight: true
            Layout.minimumHeight: 24
            clip: true
            ScrollBar.horizontal.policy: ScrollBar.AlwaysOff
            ScrollBar.vertical.policy: ScrollBar.AsNeeded

            TextArea {
                id: contentEditor
                objectName: "contentEditor"
                width: contentScroll.availableWidth
                textFormat: TextEdit.PlainText
                // An empty list item still counts as no text, and the hint
                // would sit over its bullet.
                placeholderText: length === 0 && text.indexOf("<li") < 0 ? qsTr("Write your note…") : ""
                Accessible.name: qsTr("Note content")
                wrapMode: TextEdit.Wrap
                selectByMouse: true
                persistentSelection: true
                font.family: noteWindow.editorFontFamily
                font.pixelSize: noteWindow.noteFontSize > 0 ? noteWindow.noteFontSize : 13
                color: theme.noteText
                placeholderTextColor: theme.noteTextSecondary
                // A selected image keeps its own colors under a light tint.
                selectionColor: noteWindow.selectedImage >= 0
                    ? Qt.rgba(theme.accent.r, theme.accent.g, theme.accent.b, 0.18) : theme.accent
                selectedTextColor: theme.accentText
                background: null
                onTextChanged: {
                    const grown = length - noteWindow.typedLength
                    noteWindow.typedLength = length
                    // A GIF frame redraws the document without editing it.
                    if (gifs.updating || noteWindow.loadingContent) return
                    if (text !== noteWindow.lastSyncedContent || text !== backend.draftContent) {
                        noteWindow.markContentEdited()
                        linkScan.restart()
                        if (grown > 0 && noteWindow.isRichText) Qt.callLater(noteWindow.keepTypingOutOfLinks, grown)
                        // The caret moves past typed text after this signal.
                        Qt.callLater(noteWindow.continueList)
                    }
                    noteWindow.updateImageSelection()
                    // Layout settles after this signal.
                    Qt.callLater(noteWindow.updateCodeBoxes)
                    Qt.callLater(noteWindow.updateCheckBoxes)
                    // Select all and delete clears lists, checklists and code
                    // too, rather than leaving an empty bullet behind.
                    if (length === 0 && noteWindow.deleting
                            && formatter.clearEmptyFormatting(contentEditor.textDocument)) {
                        noteWindow.typingFont(false)
                        noteWindow.markContentEdited()
                    }
                }
                onWidthChanged: {
                    noteWindow.updateImageSelection()
                    Qt.callLater(noteWindow.updateCodeBoxes)
                    Qt.callLater(noteWindow.updateCheckBoxes)
                }

                // Checklist boxes. Each covers the character Qt draws for the
                // item and toggles it when clicked.
                Repeater {
                    model: noteWindow.checkBoxes
                    delegate: Rectangle {
                        id: checkCell
                        required property var modelData
                        objectName: "checkBox"
                        z: 6
                        x: modelData.x - 22
                        y: modelData.y
                        width: 20
                        height: modelData.height
                        color: noteWindow.activeBg
                        Rectangle {
                            anchors.centerIn: parent
                            width: 15
                            height: 15
                            radius: 4
                            color: checkCell.modelData.checked ? theme.accent : "transparent"
                            border.width: checkCell.modelData.checked ? 0 : 1.5
                            border.color: checkMouse.containsMouse ? theme.accent : theme.noteTextSecondary
                            UI.AppIcon {
                                anchors.centerIn: parent
                                visible: checkCell.modelData.checked
                                name: "check"
                                size: 11
                                strokeWidth: 3.5
                                color: "white"
                            }
                        }
                        MouseArea {
                            id: checkMouse
                            anchors.fill: parent
                            hoverEnabled: true
                            cursorShape: Qt.PointingHandCursor
                            onClicked: noteWindow.toggleCheck(checkCell.modelData.position)
                        }
                    }
                }

                // Code block boxes, drawn beneath the text.
                Repeater {
                    model: noteWindow.codeBoxes
                    delegate: Rectangle {
                        required property var modelData
                        objectName: "codeBox"
                        z: -1
                        x: contentEditor.leftPadding
                        y: modelData.y
                        width: contentEditor.width - contentEditor.leftPadding - contentEditor.rightPadding
                        height: modelData.height
                        radius: 6
                        color: theme.isDark ? Qt.rgba(1, 1, 1, 0.08) : Qt.rgba(0, 0, 0, 0.06)
                        border.width: 1
                        border.color: theme.isDark ? Qt.rgba(1, 1, 1, 0.1) : Qt.rgba(0, 0, 0, 0.08)
                    }
                }
                // Copy buttons for the code boxes. They sit above the text,
                // unlike the boxes, so they stay clickable.
                Repeater {
                    model: noteWindow.codeBoxes
                    delegate: UI.StyledButton {
                        id: copyCode
                        required property var modelData
                        objectName: "copyCodeButton"
                        property bool copied: false
                        z: 6
                        x: contentEditor.width - contentEditor.rightPadding - width - 4
                        y: modelData.y + 4
                        text: copied ? qsTr("Copied") : ""
                        iconName: copied ? "check" : "copy"
                        iconSize: 12
                        font.pixelSize: 11
                        theme: noteWindow.theme
                        variant: "ghost"
                        implicitHeight: 22
                        padding: 3
                        focusPolicy: Qt.NoFocus
                        opacity: copied || hovered || codeHover.hovered ? 1 : 0.55
                        ToolTip.visible: hovered && !copied
                        ToolTip.text: qsTr("Copy code")
                        HoverHandler { id: codeHover }
                        onClicked: {
                            // Paragraph breaks come back as U+2029; other apps expect \n.
                            const code = contentEditor.getText(modelData.start, modelData.end).replace(/[\u2028\u2029]/g, "\n")
                            if (backend.copyToClipboard(code)) {
                                copied = true
                                copiedTimer.restart()
                            }
                        }
                        Timer { id: copiedTimer; interval: 1500; onTriggered: copyCode.copied = false }
                    }
                }
                // Any other selection ends image resizing.
                onSelectionStartChanged: if (noteWindow.selectedImage >= 0 && selectionStart !== noteWindow.selectedImage) noteWindow.selectedImage = -1
                onSelectionEndChanged: if (noteWindow.selectedImage >= 0 && selectionEnd !== noteWindow.selectedImage + 1) noteWindow.selectedImage = -1

                // Enter on a ``` line opens or closes a code block, on an empty
                // last code line ends the block, and on an empty list item
                // ends the list.
                Keys.onReturnPressed: function(event) {
                    if (event.modifiers !== Qt.NoModifier) {
                        event.accepted = false
                        return
                    }
                    if (noteWindow.codeFence() || noteWindow.leaveCodeBlock() || noteWindow.leaveEmptySubItem()) {
                        event.accepted = true
                        return
                    }
                    if (noteWindow.isRichText
                            && formatter.endEmptyListItem(contentEditor.textDocument, contentEditor.cursorPosition)) {
                        noteWindow.markContentEdited()
                        event.accepted = true
                        return
                    }
                    event.accepted = false
                }
                Keys.onDownPressed: function(event) {
                    const caret = positionToRectangle(cursorPosition)
                    event.accepted = event.modifiers === Qt.NoModifier && !noteWindow.hasTextSelection
                        && caret.y >= positionToRectangle(length).y && noteWindow.openLineAfterCode()
                }
                Keys.onEscapePressed: function(event) {
                    if (noteWindow.findOpen) {
                        noteWindow.closeFind()
                        event.accepted = true
                        return
                    }
                    event.accepted = noteWindow.selectedImage >= 0
                    if (event.accepted) contentEditor.deselect()
                }
                // Tab and Shift+Tab move list items a level in or out.
                Keys.onTabPressed: function(event) { event.accepted = noteWindow.indent(1) }
                Keys.onBacktabPressed: function(event) { event.accepted = noteWindow.indent(-1) }
                Keys.onPressed: function(event) {
                    noteWindow.deleting = event.key === Qt.Key_Backspace || event.key === Qt.Key_Delete
                        || event.matches(StandardKey.Cut)
                    if (noteWindow.deleting) Qt.callLater(function() { noteWindow.deleting = false })
                    // Ctrl+Shift+V pastes plain text without external HTML styling.
                    if ((event.modifiers & Qt.ControlModifier) && (event.modifiers & Qt.ShiftModifier)
                            && event.key === Qt.Key_V) {
                        const plain = backend.getClipboardText()
                        if (plain.length > 0) {
                            if (noteWindow.hasTextSelection) {
                                contentEditor.remove(contentEditor.selectionStart, contentEditor.selectionEnd)
                            }
                            contentEditor.insert(contentEditor.cursorPosition, plain)
                        }
                        event.accepted = true
                        return
                    }
                    if (event.matches(StandardKey.Paste)) {
                        event.accepted = noteWindow.pasteImages()
                    }
                }

                // A plain click on a link opens it and a click on an image
                // selects it for resizing; anywhere else the click places the
                // caret as usual.
                TapHandler {
                    acceptedButtons: Qt.LeftButton
                    onTapped: function(eventPoint) {
                        const x = eventPoint.position.x
                        const y = eventPoint.position.y
                        const link = noteWindow.linkAt(x, y)
                        const end = contentEditor.positionToRectangle(contentEditor.length)
                        if (link.length > 0) noteWindow.openLink(link)
                        else if (y > end.y + end.height && noteWindow.openLineAfterCode()) return
                        else noteWindow.selectImageAt(x, y)
                    }
                    // Double-clicking an image keeps it selected for resizing;
                    // its menu has View Full Size.
                    onDoubleTapped: function(eventPoint) {
                        noteWindow.selectImageAt(eventPoint.position.x, eventPoint.position.y)
                    }
                }

                // A right click on an image selects it and offers to save it.
                // Accepting the press also keeps the editor's own text menu
                // closed; anywhere else the click passes through to it.
                MouseArea {
                    id: editorMouse
                    anchors.fill: parent
                    acceptedButtons: Qt.RightButton
                    z: 4
                    // Qt takes the cursor of this child over any handler on the
                    // editor, so the link cursor has to be set here.
                    cursorShape: noteWindow.linkAt(linkHover.point.position.x, linkHover.point.position.y).length > 0
                        ? Qt.PointingHandCursor : Qt.IBeamCursor
                    onPressed: function(mouse) {
                        if (!noteWindow.selectImageAt(mouse.x, mouse.y)) {
                            mouse.accepted = false
                            return
                        }
                        imageMenu.popup()
                    }
                }

                // Frame and corner handle of the selected image. Dragging the
                // handle resizes the image, keeping its aspect ratio.
                Item {
                    id: imageFrame
                    objectName: "imageFrame"
                    visible: noteWindow.selectedImage >= 0
                    x: noteWindow.selectedImageRect.x
                    y: noteWindow.selectedImageRect.y
                    width: noteWindow.selectedImageRect.width
                    height: noteWindow.selectedImageRect.height
                    z: 5

                    Rectangle {
                        anchors.fill: parent
                        color: "transparent"
                        border.width: 2
                        border.color: theme.accent
                        radius: 2
                    }

                    Rectangle {
                        visible: resizeHandle.pressed
                        anchors.left: parent.left
                        anchors.top: parent.top
                        anchors.margins: 6
                        width: sizeLabel.implicitWidth + 12
                        height: sizeLabel.implicitHeight + 6
                        radius: height / 2
                        color: Qt.rgba(0, 0, 0, 0.65)
                        Label {
                            id: sizeLabel
                            anchors.centerIn: parent
                            text: qsTr("%1 × %2").arg(Math.round(imageFrame.width)).arg(Math.round(imageFrame.height))
                            color: "white"
                            font.pixelSize: 11
                        }
                    }

                    Rectangle {
                        id: handleDot
                        width: 14
                        height: 14
                        radius: 7
                        x: parent.width - width / 2 - 1
                        y: parent.height - height / 2 - 1
                        color: theme.accent
                        border.width: 2
                        border.color: "white"

                        MouseArea {
                            id: resizeHandle
                            objectName: "imageResizeHandle"
                            anchors.fill: parent
                            anchors.margins: -6
                            cursorShape: Qt.SizeFDiagCursor
                            preventStealing: true
                            property real startX: 0
                            property real startWidth: 0
                            onPressed: function(mouse) {
                                startX = mapToItem(null, mouse.x, mouse.y).x
                                startWidth = imageFrame.width
                            }
                            onPositionChanged: function(mouse) {
                                if (!pressed) return
                                const dx = mapToItem(null, mouse.x, mouse.y).x - startX
                                noteWindow.resizeSelectedImage(startWidth + dx)
                            }
                        }
                    }
                }
                // Where the pointer is, for the cursor of editorMouse.
                HoverHandler { id: linkHover }
            }
        }

        // Attached files; click one to open, save or remove it.
        Flow {
            id: attachmentFlow
            objectName: "attachmentFlow"
            visible: noteWindow.attachments.length > 0 && !noteWindow.collapsed
            Layout.fillWidth: true
            Layout.preferredHeight: implicitHeight
            spacing: 4
            Repeater {
                model: noteWindow.attachments
                delegate: Rectangle {
                    id: fileChip
                    required property var modelData
                    objectName: "attachmentChip"
                    height: 26
                    width: Math.min(fileRow.implicitWidth + 16, attachmentFlow.width)
                    radius: 8
                    color: fileHover.hovered ? (theme.isDark ? Qt.rgba(1, 1, 1, 0.14) : Qt.rgba(0, 0, 0, 0.1))
                        : (theme.isDark ? Qt.rgba(1, 1, 1, 0.08) : Qt.rgba(0, 0, 0, 0.06))
                    RowLayout {
                        id: fileRow
                        anchors.fill: parent
                        anchors.leftMargin: 8
                        anchors.rightMargin: 8
                        spacing: 5
                        UI.AppIcon { name: "paperclip"; size: 12; color: theme.noteTextSecondary }
                        Label {
                            text: fileChip.modelData.name
                            textFormat: Text.PlainText
                            elide: Text.ElideMiddle
                            font.pixelSize: 11
                            color: theme.noteText
                            Layout.fillWidth: true
                            Layout.maximumWidth: attachmentFlow.width - 80
                        }
                        Label {
                            text: noteWindow.formatSize(fileChip.modelData.size)
                            font.pixelSize: 10
                            color: theme.noteTextSecondary
                        }
                    }
                    HoverHandler { id: fileHover; cursorShape: Qt.PointingHandCursor }
                    TapHandler {
                        acceptedButtons: Qt.LeftButton | Qt.RightButton
                        onTapped: function(eventPoint) {
                            attachmentMenu.attachment = fileChip.modelData
                            attachmentMenu.popup(fileChip, eventPoint.position.x, eventPoint.position.y)
                        }
                        onDoubleTapped: noteWindow.openAttachment(fileChip.modelData)
                    }
                    ToolTip.visible: fileHover.hovered
                    ToolTip.text: fileChip.modelData.openable
                        ? qsTr("Double-click to open; click for more")
                        : qsTr("Programs and scripts are never opened from a note; save it to use it")
                    ToolTip.delay: 500
                }
            }
        }

        // Find and replace (Ctrl+F / Ctrl+H).
        Rectangle {
            id: findBar
            objectName: "findBar"
            property alias query: findField.text
            property alias replacement: replaceField.text
            property bool caseSensitive: false
            property bool replaceShown: false
            property string status: ""
            function focusQuery() {
                findField.forceActiveFocus()
                findField.selectAll()
            }
            visible: noteWindow.findOpen && !noteWindow.collapsed
            Layout.fillWidth: true
            implicitHeight: findColumn.implicitHeight + 12
            radius: 10
            color: theme.isDark ? Qt.rgba(1, 1, 1, 0.05) : Qt.rgba(0, 0, 0, 0.04)
            border.width: 1
            border.color: theme.isDark ? Qt.rgba(1, 1, 1, 0.08) : Qt.rgba(0, 0, 0, 0.06)
            onQueryChanged: { status = ""; noteWindow.runFind(0) }
            onCaseSensitiveChanged: noteWindow.runFind(0)

            component BarButton: UI.StyledButton {
                property string hint: ""
                theme: noteWindow.theme
                variant: "ghost"
                iconSize: 13
                implicitWidth: 24
                implicitHeight: 24
                padding: 0
                focusPolicy: Qt.NoFocus
                ToolTip.visible: hovered && hint.length > 0
                ToolTip.text: hint
            }

            ColumnLayout {
                id: findColumn
                anchors.fill: parent
                anchors.margins: 6
                spacing: 4

                RowLayout {
                    spacing: 2
                    Layout.fillWidth: true
                    TextField {
                        id: findField
                        objectName: "findField"
                        Layout.fillWidth: true
                        Layout.minimumWidth: 60
                        implicitHeight: 26
                        font.pixelSize: 12
                        placeholderText: qsTr("Find in note")
                        selectByMouse: true
                        color: theme.noteText
                        placeholderTextColor: theme.noteTextSecondary
                        background: Rectangle { color: "transparent" }
                        Keys.onReturnPressed: function(event) { noteWindow.runFind(event.modifiers & Qt.ShiftModifier ? -1 : 1) }
                        Keys.onEscapePressed: noteWindow.closeFind()
                    }
                    Label {
                        objectName: "findCount"
                        text: findBar.status.length ? findBar.status
                            : (findField.text.length === 0 ? "" : (noteWindow.findMatches.length === 0 ? qsTr("No matches")
                                : qsTr("%1 of %2").arg(noteWindow.findIndex + 1).arg(noteWindow.findMatches.length)))
                        font.pixelSize: 11
                        color: noteWindow.findMatches.length === 0 && findField.text.length ? theme.danger : theme.noteTextSecondary
                    }
                    BarButton {
                        text: "Aa"
                        font.pixelSize: 11
                        variant: findBar.caseSensitive ? "accent" : "ghost"
                        hint: qsTr("Match case")
                        onClicked: findBar.caseSensitive = !findBar.caseSensitive
                    }
                    BarButton { iconName: "chevron-up"; hint: qsTr("Previous (Shift+Enter)"); onClicked: noteWindow.runFind(-1) }
                    BarButton { iconName: "chevron-down"; hint: qsTr("Next (Enter)"); onClicked: noteWindow.runFind(1) }
                    BarButton {
                        iconName: "replace"
                        variant: findBar.replaceShown ? "accent" : "ghost"
                        hint: qsTr("Replace")
                        onClicked: findBar.replaceShown = !findBar.replaceShown
                    }
                    BarButton { iconName: "x"; hint: qsTr("Close (Esc)"); onClicked: noteWindow.closeFind() }
                }
                RowLayout {
                    visible: findBar.replaceShown
                    spacing: 4
                    Layout.fillWidth: true
                    TextField {
                        id: replaceField
                        objectName: "replaceField"
                        Layout.fillWidth: true
                        Layout.minimumWidth: 60
                        implicitHeight: 26
                        font.pixelSize: 12
                        placeholderText: qsTr("Replace with")
                        selectByMouse: true
                        color: theme.noteText
                        placeholderTextColor: theme.noteTextSecondary
                        background: Rectangle { color: "transparent" }
                        Keys.onReturnPressed: noteWindow.replaceCurrent()
                        Keys.onEscapePressed: noteWindow.closeFind()
                    }
                    UI.StyledButton {
                        text: qsTr("Replace")
                        theme: noteWindow.theme
                        font.pixelSize: 11
                        implicitHeight: 24
                        focusPolicy: Qt.NoFocus
                        enabled: noteWindow.findIndex >= 0
                        onClicked: noteWindow.replaceCurrent()
                    }
                    UI.StyledButton {
                        text: qsTr("All")
                        theme: noteWindow.theme
                        font.pixelSize: 11
                        implicitHeight: 24
                        focusPolicy: Qt.NoFocus
                        enabled: noteWindow.findMatches.length > 0
                        onClicked: noteWindow.replaceAll()
                    }
                }
            }
        }
    }

    // Images and GIFs dragged from a file manager are added where they are
    // dropped, or at the end when dropped outside the text.
    DropArea {
        id: imageDrop
        objectName: "imageDrop"
        anchors.fill: parent
        enabled: !noteWindow.collapsed
        z: 30
        property bool acceptable: false
        onEntered: function(drag) {
            acceptable = drag.hasUrls && drag.urls.some(function(url) { return url.toString().startsWith("file:") })
            drag.accepted = acceptable
            if (acceptable) drag.acceptProposedAction()
        }
        onExited: acceptable = false
        onDropped: function(drop) {
            acceptable = false
            const point = imageDrop.mapToItem(contentEditor, drop.x, drop.y)
            const inside = point.x >= 0 && point.y >= 0 && point.x <= contentEditor.width && point.y <= contentEditor.height
            const position = inside ? contentEditor.positionAt(point.x, point.y) : contentEditor.length
            // Images go into the text; other files become attachments.
            const files = drop.urls.filter(function(url) {
                const text = url.toString()
                return text.startsWith("file:") && !noteWindow.isImageUrl(text)
            })
            const added = noteWindow.insertImages(drop.urls, position) + noteWindow.attachFiles(files)
            if (added > 0) drop.acceptProposedAction()
        }

        Rectangle {
            anchors.fill: parent
            anchors.margins: 4
            visible: imageDrop.containsDrag && imageDrop.acceptable
            color: Qt.rgba(theme.accent.r, theme.accent.g, theme.accent.b, 0.08)
            border.width: 2
            border.color: theme.accent
            radius: 8
            Label {
                anchors.centerIn: parent
                text: qsTr("Drop to add to the note — images go into the text, other files are attached")
                width: parent.width - 24
                wrapMode: Text.WordWrap
                horizontalAlignment: Text.AlignHCenter
                color: theme.noteText
                font.pixelSize: 13
                font.weight: Font.DemiBold
            }
        }
    }

    Dialog {
        id: removeAttachmentDialog
        property var attachment: ({})
        anchors.centerIn: parent
        // Fixed, so retranslating its buttons cannot resize it in a loop.
        implicitWidth: Math.min(340, noteWindow.width - 24)
        title: qsTr("Remove this file?")
        modal: true
        standardButtons: Dialog.Yes | Dialog.No
        Label {
            text: qsTr("“%1” will be removed from the note and deleted from BetterNotes' storage.").arg(removeAttachmentDialog.attachment.name || "")
            wrapMode: Text.WordWrap
            width: Math.min(300, noteWindow.width - 64)
        }
        onAccepted: {
            backend.removeAttachment(attachment.id)
            noteWindow.refreshAttachments()
        }
    }

    // Puts an address behind the selected text, or changes or removes one.
    Dialog {
        id: linkDialog
        objectName: "linkDialog"
        property int start: 0
        property int end: 0
        property alias address: linkField.text
        anchors.centerIn: parent
        // Fixed, so retranslating its buttons cannot resize it in a loop.
        implicitWidth: Math.min(340, noteWindow.width - 24)
        title: qsTr("Link")
        modal: true
        standardButtons: Dialog.Ok | Dialog.Cancel
        onOpened: { linkField.forceActiveFocus(); linkField.selectAll() }
        UI.StyledTextField {
            id: linkField
            theme: noteWindow.theme
            width: Math.min(300, noteWindow.width - 64)
            placeholderText: qsTr("https://… (empty removes the link)")
            inputMethodHints: Qt.ImhUrlCharactersOnly
            onAccepted: linkDialog.accept()
        }
        onAccepted: noteWindow.setLink(start, end, address)
    }

    Dialog {
        id: deleteDialog
        anchors.centerIn: parent
        // Fixed, so retranslating its buttons cannot resize it in a loop.
        implicitWidth: Math.min(340, noteWindow.width - 24)
        title: qsTr("Move this note to the trash?")
        modal: true
        standardButtons: Dialog.Yes | Dialog.No
        Label { text: qsTr("You can restore it from the library's Trash for 30 days. Unsaved edits are not kept."); wrapMode: Text.WordWrap; width: Math.min(300, noteWindow.width - 64) }
        onAccepted: noteWindow.deleteConfirmed()
    }
    Dialog {
        id: discardDialog
        anchors.centerIn: parent
        // Fixed, so retranslating its buttons cannot resize it in a loop.
        implicitWidth: Math.min(340, noteWindow.width - 24)
        title: qsTr("Discard changes and close?")
        modal: true
        standardButtons: Dialog.Yes | Dialog.No
        Label {
            text: qsTr("Unsaved text will be lost. If storage is unavailable, this window may reopen next time.")
            wrapMode: Text.WordWrap
            width: Math.min(300, noteWindow.width - 64)
        }
        onAccepted: {
            noteWindow.persist(false)
            noteWindow.retiring = true
            noteWindow.close()
        }
    }
    Dialog {
        id: reloadDialog
        anchors.centerIn: parent
        // Fixed, so retranslating its buttons cannot resize it in a loop.
        implicitWidth: Math.min(340, noteWindow.width - 24)
        title: qsTr("Discard unsaved changes?")
        modal: true
        standardButtons: Dialog.Yes | Dialog.No
        Label { text: qsTr("Reload the saved note and discard this draft?"); wrapMode: Text.WordWrap; width: Math.min(300, noteWindow.width - 64) }
        onAccepted: backend.reloadNote()
    }
    // Native system resize handles for frameless window
    MouseArea {
        id: rightResize
        anchors.top: parent.top
        anchors.bottom: parent.bottom
        anchors.right: parent.right
        anchors.topMargin: 12
        anchors.bottomMargin: 16
        width: 8
        cursorShape: Qt.SizeHorCursor
        z: 20
        onPressed: function(mouse) {
            if (mouse.button !== Qt.LeftButton) return
            if (noteWindow.widget) noteWindow.beginWidgetGesture("resize", Qt.RightEdge, rightResize, mouse)
            else noteWindow.startSystemResize(Qt.RightEdge)
        }
        onPositionChanged: function(mouse) {
            if (pressed && noteWindow.widget) noteWindow.continueWidgetGesture(rightResize, mouse)
        }
        onReleased: if (noteWindow.widget) noteWindow.endWidgetGesture()
        onCanceled: if (noteWindow.widget) noteWindow.endWidgetGesture()
    }

    MouseArea {
        id: leftResize
        anchors.top: parent.top
        anchors.bottom: parent.bottom
        anchors.left: parent.left
        anchors.topMargin: 12
        anchors.bottomMargin: 16
        width: 8
        cursorShape: Qt.SizeHorCursor
        z: 20
        onPressed: function(mouse) {
            if (mouse.button !== Qt.LeftButton) return
            if (noteWindow.widget) noteWindow.beginWidgetGesture("resize", Qt.LeftEdge, leftResize, mouse)
            else noteWindow.startSystemResize(Qt.LeftEdge)
        }
        onPositionChanged: function(mouse) {
            if (pressed && noteWindow.widget) noteWindow.continueWidgetGesture(leftResize, mouse)
        }
        onReleased: if (noteWindow.widget) noteWindow.endWidgetGesture()
        onCanceled: if (noteWindow.widget) noteWindow.endWidgetGesture()
    }

    MouseArea {
        id: bottomResize
        anchors.left: parent.left
        anchors.right: parent.right
        anchors.bottom: parent.bottom
        anchors.leftMargin: 16
        anchors.rightMargin: 16
        height: 8
        cursorShape: Qt.SizeVerCursor
        z: 20
        enabled: !noteWindow.collapsed
        onPressed: function(mouse) {
            if (mouse.button !== Qt.LeftButton) return
            if (noteWindow.widget) noteWindow.beginWidgetGesture("resize", Qt.BottomEdge, bottomResize, mouse)
            else noteWindow.startSystemResize(Qt.BottomEdge)
        }
        onPositionChanged: function(mouse) {
            if (pressed && noteWindow.widget) noteWindow.continueWidgetGesture(bottomResize, mouse)
        }
        onReleased: if (noteWindow.widget) noteWindow.endWidgetGesture()
        onCanceled: if (noteWindow.widget) noteWindow.endWidgetGesture()
    }

    MouseArea {
        id: bottomRightResize
        anchors.right: parent.right
        anchors.bottom: parent.bottom
        width: 16
        height: 16
        cursorShape: Qt.SizeFDiagCursor
        z: 21
        enabled: !noteWindow.collapsed
        onPressed: function(mouse) {
            if (mouse.button !== Qt.LeftButton) return
            if (noteWindow.widget) noteWindow.beginWidgetGesture("resize", Qt.BottomEdge | Qt.RightEdge, bottomRightResize, mouse)
            else noteWindow.startSystemResize(Qt.BottomEdge | Qt.RightEdge)
        }
        onPositionChanged: function(mouse) {
            if (pressed && noteWindow.widget) noteWindow.continueWidgetGesture(bottomRightResize, mouse)
        }
        onReleased: if (noteWindow.widget) noteWindow.endWidgetGesture()
        onCanceled: if (noteWindow.widget) noteWindow.endWidgetGesture()

        Rectangle {
            anchors.right: parent.right
            anchors.bottom: parent.bottom
            anchors.margins: 4
            width: 8
            height: 8
            color: "transparent"
            border.width: 1
            border.color: noteWindow.activeBorder
            opacity: 0.5
            radius: 2
        }
    }

    MouseArea {
        id: bottomLeftResize
        anchors.left: parent.left
        anchors.bottom: parent.bottom
        width: 16
        height: 16
        cursorShape: Qt.SizeBDiagCursor
        z: 21
        enabled: !noteWindow.collapsed
        onPressed: function(mouse) {
            if (mouse.button !== Qt.LeftButton) return
            if (noteWindow.widget) noteWindow.beginWidgetGesture("resize", Qt.BottomEdge | Qt.LeftEdge, bottomLeftResize, mouse)
            else noteWindow.startSystemResize(Qt.BottomEdge | Qt.LeftEdge)
        }
        onPositionChanged: function(mouse) {
            if (pressed && noteWindow.widget) noteWindow.continueWidgetGesture(bottomLeftResize, mouse)
        }
        onReleased: if (noteWindow.widget) noteWindow.endWidgetGesture()
        onCanceled: if (noteWindow.widget) noteWindow.endWidgetGesture()
    }

    Shortcut { sequences: [StandardKey.Save]; context: Qt.WindowShortcut; onActivated: noteWindow.flush() && noteWindow.persist(true) }
    Shortcut { sequences: [StandardKey.Close]; context: Qt.WindowShortcut; onActivated: noteWindow.dismissNote() }
    Shortcut { sequences: [StandardKey.Quit]; context: Qt.WindowShortcut; onActivated: noteWindow.quitRequested() }
}
