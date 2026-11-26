// Copyright 2026 Marcelo Cantos
// SPDX-License-Identifier: Apache-2.0

import AppKit

/// The status item's tooltip, supplied on demand.
///
/// Setting `NSView.toolTip` on every sample tick made AppKit re-show a visible tooltip at the
/// current mouse location each time, so a tooltip that should have closed followed the cursor
/// around the screen (2026-11-26). A tooltip rectangle with an owner is registered once; AppKit
/// asks the owner for the text only when it shows the tooltip, and `text` changes nothing on
/// screen.
final class StatusToolTip: NSObject, NSViewToolTipOwner {
    var text = ""
    private var registeredRect: NSRect?

    /// Registers the tooltip over `view`'s bounds. Call it whenever the view may have resized;
    /// it re-registers only when the bounds changed.
    func attach(to view: NSView) {
        guard registeredRect != view.bounds else { return }
        view.removeAllToolTips()
        view.toolTip = nil
        view.addToolTip(view.bounds, owner: self, userData: nil)
        registeredRect = view.bounds
    }

    func view(
        _ view: NSView,
        stringForToolTip tag: NSView.ToolTipTag,
        point: NSPoint,
        userData data: UnsafeMutableRawPointer?
    ) -> String {
        text
    }
}
