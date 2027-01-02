import AppKit
import Foundation
import KitbagCore

struct ShelfItem: Codable, Identifiable, Equatable {
  let id: UUID
  var bookmark: Data  // reference only; file contents are never stored
  var name: String
}

enum TransferMode: String { case copy, move }

/// What was asked for, before the destination is known.
enum ConvertRequest: Equatable {
  case format(ConvertFormat)
  case mergePDF
  case compress  // same format, smaller
  case cleanOnly  // same format, same pixels, no hidden data
}

/// What happens to the shelf once a conversion is done.
enum AfterConvert: String, CaseIterable, Identifiable {
  case keep  // the shelf stays exactly as it was
  case replace  // converted originals leave the shelf; the new files take their place
  case remove  // converted originals leave the shelf; nothing is added

  var id: String { rawValue }
}

/// What a request would do with the files on the shelf, for the summary line.
struct ConvertPlan: Equatable {
  var convert = 0
  var alreadyThatFormat = 0
  var unsupported = 0
  var missing = 0
  /// Whether any converted file carries camera/location info the person can choose to remove.
  var hasMetadata = false
}

/// One file's size before and after, worked out by really converting it to a scratch folder.
struct EstimateRow: Identifiable, Equatable {
  let id: UUID
  let name: String
  var before: Int64
  var after: Int64?
  var failed = false
}

/// How far along a conversion is.
struct ConvertProgress: Equatable {
  var done: Int
  var total: Int
  var title: String
}

@MainActor
final class ShelfModel: ObservableObject {
  static let maxItems = 100
  private static let storageKey = "fileshelf.items"
  private static let modeKey = "fileshelf.mode"
  private static let clearKey = "fileshelf.clearAfterDrop"
  private static let qualityKey = "fileshelf.convertQuality"
  private static let afterKey = "fileshelf.afterConvert"
  private static let stripKey = "fileshelf.stripMetadata"
  private static let levelKey = "fileshelf.compressLevel"

  @Published private(set) var items: [ShelfItem] = []
  @Published private(set) var missing: Set<UUID> = []
  @Published var message: String?
  /// Other tools' "send with…" destinations (for example Blip), offered under the shelf.
  @Published var senders: [FileSender] = []
  @Published var targetedSender: String?
  @Published var dropTargeted = false
  /// Quick switch: what happens when the stack is dropped into a folder.
  @Published var mode: TransferMode {
    didSet { defaults.set(mode.rawValue, forKey: Self.modeKey) }
  }
  /// Setting: empty the shelf after a successful copy-drop (a move always empties it).
  @Published var clearAfterDrop: Bool {
    didSet { defaults.set(clearAfterDrop, forKey: Self.clearKey) }
  }

  /// Formats the files on the shelf can be converted to (empty when nothing there is convertible).
  @Published private(set) var convertFormats: [ConvertFormat] = []
  @Published private(set) var canMerge = false
  @Published private(set) var converting: ConvertProgress?
  /// Setting: quality for JPG and HEIC, 0.05...1.
  @Published var convertQuality: Double {
    didSet { defaults.set(convertQuality, forKey: Self.qualityKey) }
  }
  /// Setting: what happens to the shelf after converting.
  @Published var afterConvert: AfterConvert {
    didSet { defaults.set(afterConvert.rawValue, forKey: Self.afterKey) }
  }
  /// Remove camera, date and location info from converted images. Remembered from the last time.
  @Published var stripMetadata: Bool {
    didSet {
      defaults.set(stripMetadata, forKey: Self.stripKey)
      if pendingConvert != nil { startEstimate() }  // the size changes with it
    }
  }
  /// Whether any file on the shelf can be compressed or cleaned in its own format.
  @Published private(set) var canOptimize = false
  /// Compress while converting (the Compress box in the confirm step).
  @Published var compressEnabled = false {
    didSet { if pendingConvert != nil { startEstimate() } }
  }
  /// Remove hidden data when compressing or cleaning in the file's own format (the Remove data box).
  @Published var cleanEnabled = false {
    didSet { if pendingConvert != nil { startEstimate() } }
  }
  @Published var compressLevel: CompressLevel {
    didSet {
      defaults.set(compressLevel.rawValue, forKey: Self.levelKey)
      if pendingConvert != nil { startEstimate() }
    }
  }
  /// Before/after sizes for the pending request.
  @Published private(set) var estimateRows: [EstimateRow] = []
  @Published private(set) var estimating = false
  /// Whether the shelf shows its list of files (to remove one) instead of only the stack.
  @Published var listExpanded = false
  private var estimateTask: Task<Void, Never>?
  /// Sizes on disk, worked out off the main thread (a folder means walking everything in it).
  @Published private(set) var sizes: [UUID: Int64] = [:]
  /// A conversion waiting for the person to say where to save it.
  @Published private(set) var pendingConvert: ConvertRequest?
  private var convertTask: Task<Void, Never>?

  private struct Access {
    let url: URL
    let scoped: Bool
  }
  private var open: [UUID: Access] = [:]
  private let defaults: UserDefaults
  private let fm = FileManager.default

  init(defaults: UserDefaults = .standard) {
    self.defaults = defaults
    mode = defaults.string(forKey: Self.modeKey).flatMap(TransferMode.init) ?? .copy
    clearAfterDrop = defaults.bool(forKey: Self.clearKey)
    afterConvert = defaults.string(forKey: Self.afterKey).flatMap(AfterConvert.init) ?? .keep
    stripMetadata = defaults.bool(forKey: Self.stripKey)
    compressLevel = defaults.string(forKey: Self.levelKey).flatMap(CompressLevel.init) ?? .medium
    convertQuality = defaults.object(forKey: Self.qualityKey) as? Double ?? 0.85
    Task.detached { cleanOldPastes(root: PastedItems.root.path) }
    if let data = defaults.data(forKey: Self.storageKey),
      let saved = try? JSONDecoder().decode([ShelfItem].self, from: data)
    {
      items = saved
    }
  }

  // MARK: Items

  func add(_ urls: [URL]) {
    refresh()  // so a restored file isn't added twice
    message = nil
    // A web link dropped on the shelf becomes a small link file, so it can be sent like any file.
    let urls = urls.compactMap { $0.isFileURL ? $0 : Self.writeLink($0) }
    for url in urls where url.isFileURL {
      guard items.count < Self.maxItems else {
        message = String(localized: "The shelf is full (\(Self.maxItems) items).")
        break
      }
      let path = url.standardizedFileURL.path
      if open.values.contains(where: { $0.url.standardizedFileURL.path == path }) { continue }
      do {
        let item = ShelfItem(
          id: UUID(), bookmark: try Self.makeBookmark(url), name: url.lastPathComponent)
        items.append(item)
        open[item.id] = Access(url: url, scoped: url.startAccessingSecurityScopedResource())
      } catch {
        message = String(
          localized: "Couldn't add “\(url.lastPathComponent)”: \(error.localizedDescription)")
      }
    }
    save()
    if !urls.isEmpty, !items.isEmpty { senders.forEach { $0.prepare?() } }
  }

  /// Sends the whole shelf, or just `urls` when given. After the whole shelf was sent, it is cleared.
  func send(with sender: FileSender, urls: [URL]? = nil) {
    let files = urls ?? items.compactMap { url(for: $0.id) }
    guard !files.isEmpty else { return }
    Task {
      let result = await sender.send(files)
      message = result.message
      if result.success, urls == nil { clear() }
    }
  }

  func remove(_ id: UUID) {
    stopAccess(id)
    items.removeAll { $0.id == id }
    missing.remove(id)
    save()
    if items.isEmpty { senders.forEach { $0.release?() } }
  }

  func clear() {
    for id in Array(open.keys) { stopAccess(id) }
    items.removeAll()
    missing.removeAll()
    save()
    senders.forEach { $0.release?() }
  }

  func shutdown() {
    convertTask?.cancel()
    estimateTask?.cancel()
    for id in Array(open.keys) { stopAccess(id) }
  }

  /// Re-resolves every bookmark: picks up moved files, flags deleted ones.
  func refresh() {
    // The message stays: it may be the result of a conversion the person came back to read.
    let oldItems = items, oldMissing = missing
    var gone = Set<UUID>()
    for i in items.indices {
      if let url = resolve(at: i) {
        if items[i].name != url.lastPathComponent { items[i].name = url.lastPathComponent }
      } else {
        gone.insert(items[i].id)
      }
    }
    missing = gone
    if items != oldItems || missing != oldMissing { save() }
    updateSizes(refreshAll: true)
  }

  /// Small system icon from the already-resolved path; never touches the file system state.
  func icon(for id: UUID, size: CGFloat = 24) -> NSImage {
    let i =
      open[id].map { NSWorkspace.shared.icon(forFile: $0.url.path) }
      ?? NSWorkspace.shared.icon(for: .data)
    i.size = NSSize(width: size, height: size)
    return i
  }

  /// Size on disk of an item, if it can be found.
  func fileSize(for id: UUID) -> Int64? { sizes[id] }

  /// Measures what is missing from `sizes` (or everything) in the background.
  private func updateSizes(refreshAll: Bool = false) {
    let ids = Set(items.map(\.id))
    sizes = sizes.filter { ids.contains($0.key) }
    let wanted = items.compactMap { item in
      url(forOpen: item.id).map { (id: item.id, url: $0) }
    }.filter { refreshAll || sizes[$0.id] == nil }
    guard !wanted.isEmpty else { return }
    Task { [weak self] in
      let measured = await Task.detached { wanted.map { ($0.id, Int64(sizeOnDisk(path: $0.url.path))) } }.value
      guard let self else { return }
      let still = Set(self.items.map(\.id))
      for (id, size) in measured where still.contains(id) { self.sizes[id] = size }
    }
  }

  /// Lets the person add files or folders with the standard open panel.
  func addFromPicker() {
    let panel = NSOpenPanel()
    panel.canChooseFiles = true
    panel.canChooseDirectories = true
    panel.allowsMultipleSelection = true
    panel.prompt = String(localized: "Add")
    NSApp.activate(ignoringOtherApps: true)
    // Not modal: the pop-up may close behind the panel, and the shelf carries on regardless.
    panel.begin { [weak self] response in
      MainActor.assumeIsolated {
        guard response == .OK, let self else { return }
        self.add(panel.urls)
      }
    }
  }

  /// The resolved URL of an item already in use (no bookmark work); nil until the shelf has resolved it.
  func url(forOpen id: UUID) -> URL? { open[id]?.url }

  func url(for id: UUID) -> URL? {
    items.firstIndex { $0.id == id }.flatMap { resolve(at: $0) }
  }

  private func resolve(at i: Int) -> URL? {
    let item = items[i]
    if let a = open[item.id] {
      if fm.fileExists(atPath: a.url.path) { return a.url }
      stopAccess(item.id)  // moved or deleted: fall through to bookmark
    }
    var stale = false
    guard let url = Self.resolveBookmark(item.bookmark, stale: &stale) else { return nil }
    let scoped = url.startAccessingSecurityScopedResource()
    guard fm.fileExists(atPath: url.path) else {
      if scoped { url.stopAccessingSecurityScopedResource() }
      return nil
    }
    open[item.id] = Access(url: url, scoped: scoped)
    if stale, let fresh = try? Self.makeBookmark(url) { items[i].bookmark = fresh }
    return url
  }

  private func stopAccess(_ id: UUID) {
    if let a = open.removeValue(forKey: id), a.scoped {
      a.url.stopAccessingSecurityScopedResource()
    }
  }

  private func save() {
    defaults.set(try? JSONEncoder().encode(items), forKey: Self.storageKey)
    updateConvertOptions()
    updateSizes()
  }

  private static func makeBookmark(_ url: URL) throws -> Data {
    // Unsandboxed runs (tests) may reject security scope; plain bookmarks still work there.
    if let d = try? url.bookmarkData(options: .withSecurityScope) { return d }
    return try url.bookmarkData()
  }

  private static func resolveBookmark(_ data: Data, stale: inout Bool) -> URL? {
    if let u = try? URL(
      resolvingBookmarkData: data, options: .withSecurityScope, relativeTo: nil,
      bookmarkDataIsStale: &stale)
    {
      return u
    }
    return try? URL(
      resolvingBookmarkData: data, options: [], relativeTo: nil, bookmarkDataIsStale: &stale)
  }
}

// MARK: Converting

extension ShelfModel {
  private var shelfFiles: [(id: UUID, url: URL)] {
    items.compactMap { item in url(forOpen: item.id).map { (item.id, $0) } }
  }

  func updateConvertOptions() {
    let files = shelfFiles.map(\.url)
    convertFormats = Converter.formats(for: files)
    canMerge = Converter.mergeable(files).count >= 2
    canOptimize = files.contains { Converter.sameFormat(of: $0) != nil }
    // Files were added or removed while a request is waiting: drop it if it no longer fits,
    // otherwise measure again.
    switch pendingConvert {
    case .format(let f)? where !convertFormats.contains(f): cancelRequest()
    case .mergePDF? where !canMerge: cancelRequest()
    case .compress? where !canOptimize, .cleanOnly? where !canOptimize: cancelRequest()
    case nil: break
    default: if converting == nil { startEstimate() }
    }
  }

  func cancelConvert() { convertTask?.cancel() }

  /// What the pending request does for compression and hidden data.
  func options(for request: ConvertRequest) -> ConvertOptions {
    var o = ConvertOptions(quality: convertQuality)
    switch request {
    case .compress, .cleanOnly:  // both boxes are shown for either; they start from what was tapped
      o.compress = compressEnabled ? compressLevel : nil
      o.stripMetadata = cleanEnabled
    case .format: o.compress = compressEnabled ? compressLevel : nil; o.stripMetadata = stripMetadata
    case .mergePDF: break
    }
    return o
  }

  /// A summary of what the pending request will do.
  func plan(for request: ConvertRequest) -> ConvertPlan {
    let files = shelfFiles.map(\.url)
    var plan = ConvertPlan(missing: items.count - files.count)
    for url in files {
      let kind = Converter.kind(of: url)
      switch request {
      case .format(let f):
        if Converter.canConvert(url, to: f) {
          plan.convert += 1
          if f.isImage && kind == .image { plan.hasMetadata = true }
        } else if kind == .other { plan.unsupported += 1 } else { plan.alreadyThatFormat += 1 }
      case .mergePDF:
        if Converter.isMergeable(url) { plan.convert += 1 } else { plan.unsupported += 1 }
      case .compress, .cleanOnly:
        if Converter.sameFormat(of: url) != nil {
          plan.convert += 1
          if kind == .image { plan.hasMetadata = true }
        } else { plan.unsupported += 1 }
      }
    }
    return plan
  }

  /// Step 1: a format (or Compress, or Remove data) was tapped. The row now asks where to save.
  func requestConvert(_ request: ConvertRequest) {
    guard converting == nil else { return }
    message = nil
    compressEnabled = request == .compress
    cleanEnabled = request == .cleanOnly
    pendingConvert = request
    startEstimate()
  }

  func cancelRequest() {
    pendingConvert = nil
    estimateTask?.cancel()
    estimating = false
    estimateRows = []
  }

  /// Which files a request applies to.
  private func jobs(for request: ConvertRequest) -> [(id: UUID, url: URL)] {
    shelfFiles.filter { f in
      switch request {
      case .format(let fmt): return Converter.canConvert(f.url, to: fmt)
      case .mergePDF: return Converter.isMergeable(f.url)
      case .compress, .cleanOnly: return Converter.sameFormat(of: f.url) != nil
      }
    }
  }

  /// Really converts each file into a scratch folder to learn the true size, then deletes it.
  func startEstimate() {
    estimateTask?.cancel()
    guard let request = pendingConvert else { return }
    let options = options(for: request)
    var rows: [EstimateRow] = []
    var work: [(id: UUID, urls: [URL])] = []
    if request == .mergePDF {
      let parts = jobs(for: request)
      rows = [EstimateRow(id: UUID(), name: String(localized: "Combined PDF"), before: 0)]
      work = [(rows[0].id, parts.map(\.url))]
    } else {
      for file in jobs(for: request) {
        rows.append(EstimateRow(id: file.id, name: file.url.lastPathComponent, before: 0))
        work.append((file.id, [file.url]))
      }
    }
    estimateRows = rows
    estimating = !rows.isEmpty
    estimateTask = Task { [weak self] in
      for item in work {
        if Task.isCancelled { return }
        let cancel = CancelFlag()
        let converter = ShelfConverter(request, options.stopped(by: cancel))
        let size = try? await background(cancel: cancel) {
          estimateSize(sources: item.urls.map(\.path), merge: request == .mergePDF, converter: converter)
        }
        if Task.isCancelled { return }
        guard let self, let size else { return }
        if let i = self.estimateRows.firstIndex(where: { $0.id == item.id }) {
          self.estimateRows[i].before = Int64(size.before)
          self.estimateRows[i].after = size.after.map(Int64.init)
          self.estimateRows[i].failed = size.after == nil
        }
      }
      self?.estimating = false
    }
  }

  /// Step 2a/2b/2c: run the pending request, saving next to the originals, in a chosen folder, or
  /// over the originals (which go to the Trash).
  func runPending(saveTo destination: SavePlace) {
    guard let request = pendingConvert, converting == nil else { return }
    if (request == .compress || request == .cleanOnly) && !compressEnabled && !cleanEnabled { return }
    if case .replace = destination {
      guard Shell.confirm(
        String(localized: "Replace the originals?"),
        String(localized: "The old files go to the Trash, so you can put them back."),
        action: String(localized: "Replace"))
      else { return }
    }
    let options = options(for: request)
    cancelRequest()
    if request == .mergePDF { mergeToPDF(destination: destination) } else { run(request, options, destination) }
  }

  /// Step 2b: pick a folder first.
  func chooseFolderAndRun() {
    let panel = NSOpenPanel()
    panel.canChooseFiles = false
    panel.canChooseDirectories = true
    panel.canCreateDirectories = true
    panel.allowsMultipleSelection = false
    panel.prompt = String(localized: "Save Here")
    panel.message = String(localized: "Choose where to save the files")
    if let last = defaults.string(forKey: "fileshelf.lastSaveFolder") {
      panel.directoryURL = URL(fileURLWithPath: last)
    }
    NSApp.activate(ignoringOtherApps: true)
    // Not modal: the pop-up may close behind the panel, and the shelf carries on regardless.
    panel.begin { [weak self] response in
      MainActor.assumeIsolated {
        guard response == .OK, let url = panel.url, let self else { return }  // cancelled: nothing changes
        self.defaults.set(url.path, forKey: "fileshelf.lastSaveFolder")
        self.runPending(saveTo: .folder(path: url.path))
      }
    }
  }

  private func run(_ request: ConvertRequest, _ options: ConvertOptions, _ destination: SavePlace) {
    let files = shelfFiles
    let jobs = jobs(for: request)
    guard !jobs.isEmpty else {
      message = String(localized: "Nothing on the shelf fits.")
      return
    }
    message = nil
    let title: String
    switch request {
    case .format(let f): title = f.label
    case .compress, .cleanOnly:
      title = options.compress != nil ? String(localized: "smaller files") : String(localized: "clean files")
    case .mergePDF: title = "PDF"
    }
    converting = ConvertProgress(done: 0, total: jobs.count, title: title)
    // Compressing must never make a file bigger: then it is left as it is.
    let compressing = request == .compress || request == .cleanOnly
    let onlySmaller = compressing && options.compress != nil && !options.stripMetadata
    let cancel = CancelFlag()
    let converter = ShelfConverter(request, options.stopped(by: cancel))
    let progress = ProgressRelay { [weak self] n in self?.converting?.done = Int(n) }
    convertTask = Task { [weak self] in
      let result = try? await background(cancel: cancel) {
        convertFiles(
          sources: jobs.map(\.url.path), place: destination, onlySmaller: onlySmaller, converter: converter,
          cancel: cancel, listener: progress)
      }
      guard let self, let result else { return }
      self.finish(
        request: request, options: options, destination: destination,
        saved: result.saved.map { URL(fileURLWithPath: $0) }, sources: result.done.map { jobs[Int($0)].id },
        failed: result.failed.map { "“\($0.name)” \($0.reason)" }, skipped: files.count - jobs.count,
        noGain: Int(result.noGain), savedBytes: result.savedBytes, cancelled: result.cancelled)
    }
  }

  /// Joins the images and PDFs on the shelf, in shelf order, into one PDF.
  private func mergeToPDF(destination: SavePlace) {
    let files = jobs(for: .mergePDF)
    guard files.count >= 2 else { return }
    message = nil
    converting = ConvertProgress(done: 0, total: 1, title: "PDF")
    let cancel = CancelFlag()
    let converter = ShelfConverter(.mergePDF, ConvertOptions().stopped(by: cancel))
    convertTask = Task { [weak self] in
      do {
        let merged = try await background(cancel: cancel) {
          try mergeFiles(sources: files.map(\.url.path), place: destination, converter: converter, cancel: cancel)
        }
        let skipped = merged.skipped
        self?.finish(
          request: .mergePDF, options: ConvertOptions(), destination: destination,
          saved: [URL(fileURLWithPath: merged.path)],
          sources: files.filter { !skipped.contains($0.url.lastPathComponent) }.map(\.id),
          failed: skipped.map { "“\($0)” " + String(localized: "can't be read") }, skipped: 0,
          noGain: 0, savedBytes: 0, cancelled: false)
      } catch {
        self?.converting = nil
        // Nothing is revealed and no shelf item is removed for a merge that was cancelled.
        self?.message = cancel.isCancelled()
          ? String(localized: "Cancelled.")
          : String(localized: "Couldn't merge: the files \(error.localizedDescription).")
      }
    }
  }

  private func finish(
    request: ConvertRequest, options: ConvertOptions, destination: SavePlace, saved: [URL], sources: [UUID],
    failed: [String], skipped: Int, noGain: Int, savedBytes: Int64, cancelled: Bool
  ) {
    converting = nil
    let n = sources.count
    var lines: [String] = []
    if n > 0 {
      let files = n == 1 ? String(localized: "1 file") : String(localized: "\(n) files")
      var head: String
      switch request {
      case .format(let f): head = String(localized: "Converted \(files) to \(f.label)")
      case .mergePDF: head = String(localized: "Combined \(files) into one PDF")
      case .compress, .cleanOnly:
        switch (options.compress != nil, options.stripMetadata) {
        case (true, true): head = String(localized: "Compressed \(files) and removed hidden data")
        case (true, false): head = String(localized: "Compressed \(files)")
        default: head = String(localized: "Removed hidden data from \(files)")
        }
        if options.compress != nil, savedBytes > 0 {
          head += " · " + String(localized: "saved \(ShelfFormat.bytes(savedBytes))")
        }
      }
      lines.append((cancelled ? String(localized: "Cancelled. ") : "") + head + ".")
      if case .replace = destination {
        // The files at these paths are new, so the shelf must point at them.
        sources.forEach { remove($0) }
        add(saved)
      } else {
        switch afterConvert {
        case .keep: NSWorkspace.shared.activateFileViewerSelecting(saved)
        case .remove:
          sources.forEach { remove($0) }
          NSWorkspace.shared.activateFileViewerSelecting(saved)
        case .replace:
          sources.forEach { remove($0) }
          add(saved)  // the new files are on the shelf, ready to drag out
        }
      }
    } else if cancelled {
      lines.append(String(localized: "Cancelled."))
    }
    if noGain > 0 {
      lines.append(noGain == 1
        ? String(localized: "1 file was already as small as it can get.")
        : String(localized: "\(noGain) files were already as small as they can get."))
    }
    if skipped > 0 { lines.append(String(localized: "\(skipped) skipped.")) }
    lines.append(contentsOf: failed.map { String(localized: "Couldn't convert \($0).") })
    message = lines.isEmpty ? nil : lines.joined(separator: "\n")
  }
}

// MARK: Pasting text, links and images

extension ShelfModel {
  /// Puts whatever is on the clipboard on the shelf: copied files stay files; an image becomes a PNG;
  /// a web link becomes a link file; any other text becomes a text file. Blip then sends them like files.
  func pasteFromClipboard() {
    let pb = NSPasteboard.general
    message = nil
    if let files = pb.readObjects(forClasses: [NSURL.self], options: [.urlReadingFileURLsOnly: true]) as? [URL],
      !files.isEmpty
    {
      add(files)
      return
    }
    if let url = Self.pastedImage(pb) {
      add([url])
      return
    }
    if let text = pb.string(forType: .string)?.trimmingCharacters(in: .whitespacesAndNewlines), !text.isEmpty {
      if let file = Self.writeText(text) { add([file]) } else { message = String(localized: "Couldn't save the pasted text.") }
      return
    }
    if let url = (pb.readObjects(forClasses: [NSURL.self]) as? [URL])?.first, let file = Self.writeLink(url) {
      add([file])
      return
    }
    message = String(localized: "Nothing to paste. Copy a file, image, link or text first.")
  }

  private static func pastedImage(_ pb: NSPasteboard) -> URL? {
    var png = pb.data(forType: .png)
    if png == nil, let image = NSImage(pasteboard: pb), let tiff = image.tiffRepresentation,
      let rep = NSBitmapImageRep(data: tiff)
    {
      png = rep.representation(using: .png, properties: [:])
    }
    guard let png else { return nil }
    return pasted { try keepPastedImage(root: $0, png: png) }
  }

  /// A `.webloc` file, which opens the link when double-clicked.
  nonisolated static func writeLink(_ url: URL) -> URL? {
    pasted { try keepPastedLink(root: $0, link: url.absoluteString) }
  }

  /// A text file, or a link file when the whole text is a web link.
  nonisolated static func writeText(_ text: String) -> URL? {
    pasted { try keepPastedText(root: $0, text: text) }
  }

  /// Pasted items are files in Kitbag's caches, each in a folder of its own.
  private nonisolated static func pasted(_ write: (String) throws -> String) -> URL? {
    (try? write(PastedItems.root.path)).map { URL(fileURLWithPath: $0) }
  }
}
