//
//  DrawingCache.swift
//  Kit
//
//  A view that is asked for the same picture several times draws it once and copies it after that.
//

import Cocoa

/// Copies a view's last picture when AppKit asks for the same one again.
///
/// macOS keeps four snapshots of every menu bar item and redraws the item twice for each of them
/// after every change. One update therefore draws the same picture nine times: once on screen and
/// eight times for the snapshots. Here the first request for a picture is drawn as usual. The
/// second is rendered into a bitmap, and the copies come from that bitmap. Offscreen bitmaps
/// rasterize text and shapes with the same settings as the menu bar's contexts, so a copy matches
/// a live draw.
///
/// AppKit marks the view as needing display for each snapshot, so that request says nothing about
/// a change. The view calls `invalidate()` whenever anything it draws changes.
public final class DrawingCache {
    private struct Key: Equatable {
        let version: Int
        let epoch: Int
        let size: CGSize
        let scale: CGFloat
        /// Dynamic colors resolve against the drawing appearance; `isDarkMode` checks the view's.
        let appearance: NSAppearance.Name
        let viewAppearance: NSAppearance.Name
    }

    /// One picture per appearance: the menu bar draws on screen in a vibrant appearance and the
    /// snapshots in a plain one.
    private static let capacity = 2

    private let lock = NSLock()
    private var version = 0
    private var drawnOnce: [Key] = []
    private var images: [(key: Key, image: CGImage)] = []

    public init() {
        _ = DrawingCache.observeSystemChanges
    }

    /// Discards the cached pictures. Call whenever anything the view draws changes.
    public func invalidate() {
        self.lock.lock()
        self.version &+= 1
        self.drawnOnce.removeAll()
        self.images.removeAll()
        self.lock.unlock()
    }

    /// Runs `body`, which draws the whole of `view`'s bounds, or copies what it drew before for the
    /// same content, size, scale and appearance. Call from the view's `draw(_:)`.
    public func draw(_ view: NSView, _ body: () -> Void) {
        guard let context = NSGraphicsContext.current?.cgContext else { return body() }
        let bounds = view.bounds
        let transform = context.userSpaceToDeviceSpaceTransform
        let scale = abs(transform.a)
        let origin = bounds.origin.applying(transform)
        // Only an unrotated picture on whole device pixels can be copied without resampling.
        guard bounds.width > 0, bounds.height > 0, scale > 0, transform.b == 0, transform.c == 0,
              abs(transform.d) == scale, Self.isWhole(origin.x), Self.isWhole(origin.y),
              Self.isWhole(bounds.width * scale), Self.isWhole(bounds.height * scale) else { return body() }

        self.lock.lock()
        let key = Key(version: self.version, epoch: Self.epoch, size: bounds.size, scale: scale,
                      appearance: NSAppearance.currentDrawing().name, viewAppearance: view.effectiveAppearance.name)
        let cached = self.images.first(where: { $0.key == key })?.image
        let drawnBefore = cached == nil && self.drawnOnce.contains(key)
        if cached == nil && !drawnBefore {
            if self.drawnOnce.count >= 2 * Self.capacity { self.drawnOnce.removeFirst() }
            self.drawnOnce.append(key)
        }
        self.lock.unlock()

        if let cached {
            Self.copy(cached, into: context, bounds: bounds, flipped: view.isFlipped)
            return
        }
        // A picture asked for once is usually not asked for again, so the first request draws live.
        guard drawnBefore, let image = Self.render(view, size: bounds.size, scale: scale, body) else { return body() }

        self.lock.lock()
        if key.version == self.version {
            if self.images.count >= Self.capacity { self.images.removeFirst() }
            self.images.append((key, image))
        }
        self.lock.unlock()
        Self.copy(image, into: context, bounds: bounds, flipped: view.isFlipped)
    }

    private static func isWhole(_ value: CGFloat) -> Bool {
        abs(value - value.rounded()) < 0.001
    }

    private static func render(_ view: NSView, size: CGSize, scale: CGFloat, _ body: () -> Void) -> CGImage? {
        // The window's color space is the one AppKit gives the snapshot bitmaps, so copies into
        // those need no color conversion.
        guard let space = view.window?.colorSpace?.cgColorSpace ?? CGColorSpace(name: CGColorSpace.sRGB),
              space.model == .rgb,
              let context = CGContext(
                data: nil, width: Int((size.width * scale).rounded()), height: Int((size.height * scale).rounded()),
                bitsPerComponent: 8, bytesPerRow: 0, space: space,
                bitmapInfo: CGImageAlphaInfo.premultipliedFirst.rawValue | CGBitmapInfo.byteOrder32Little.rawValue
              ) else { return nil }
        let bounds = view.bounds
        context.scaleBy(x: scale, y: scale)
        if view.isFlipped {
            context.translateBy(x: 0, y: size.height)
            context.scaleBy(x: 1, y: -1)
        }
        context.translateBy(x: -bounds.minX, y: -bounds.minY)

        NSGraphicsContext.saveGraphicsState()
        NSGraphicsContext.current = NSGraphicsContext(cgContext: context, flipped: view.isFlipped)
        body()
        NSGraphicsContext.restoreGraphicsState()
        return context.makeImage()
    }

    private static func copy(_ image: CGImage, into context: CGContext, bounds: CGRect, flipped: Bool) {
        context.saveGState()
        if flipped {
            context.translateBy(x: 0, y: bounds.minY + bounds.maxY)
            context.scaleBy(x: 1, y: -1)
        }
        context.interpolationQuality = .none
        context.draw(image, in: bounds)
        context.restoreGState()
    }

    // MARK: - System changes

    // Accent and highlight colors, accessibility contrast and displays can change what the same
    // content looks like without changing the appearance name, so they start a new epoch.
    private static let epochLock = NSLock()
    private static var _epoch = 0
    private static var epoch: Int {
        epochLock.lock()
        defer { epochLock.unlock() }
        return _epoch
    }

    private static let observeSystemChanges: Void = {
        let newEpoch: (Notification) -> Void = { _ in
            DrawingCache.epochLock.lock()
            DrawingCache._epoch &+= 1
            DrawingCache.epochLock.unlock()
        }
        let center = NotificationCenter.default
        center.addObserver(forName: NSColor.systemColorsDidChangeNotification, object: nil, queue: nil, using: newEpoch)
        center.addObserver(forName: NSApplication.didChangeScreenParametersNotification, object: nil, queue: nil, using: newEpoch)
        NSWorkspace.shared.notificationCenter.addObserver(
            forName: NSWorkspace.accessibilityDisplayOptionsDidChangeNotification, object: nil, queue: nil, using: newEpoch
        )
    }()
}
