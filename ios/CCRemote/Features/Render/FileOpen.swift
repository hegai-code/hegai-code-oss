import SwiftUI
import UIKit
import QuickLook
import CCRemoteKit

// ============================================================================
// Открытие файлов, на которые сослался агент (ТЗ «ссылки агента на файлы»).
//
// Два входа ведут в одно место: тап по ссылке `[текст](/home/…/a.pdf)` в ответе
// (`MarkdownText` переписывает её на `ccremote-file:`) и тап по чипу под ответом
// (`FileChipItem`). Оба зовут `openURL`, а ловит его `FileLinkOpening` на экране
// сессии: только там известны машина и папка. Всё остальное он отдаёт внешнему
// обработчику (отчёты платформы — `RootView`).
//
//  - картинка и markdown — то же превью, что уже есть (`fs.peek`);
//  - остальное — `fs.download` окнами во временную папку, под ИСХОДНЫМ именем
//    (QuickLook и «Поделиться» берут название из файла), потом QuickLook с
//    кнопкой «Поделиться»; не превьюится — лист «Поделиться».
//
// Границы доступа не расширяются: агент читает только внутри папки сессии.
// ============================================================================

/// Идентифицируемый URL для `sheet(item:)`.
struct OpenedFile: Identifiable {
    let id = UUID()
    let url: URL
}

@MainActor
@Observable
final class FileOpenModel {
    struct Busy: Equatable {
        var name: String
        var fraction: Double?
    }
    struct Picture: Identifiable { let id = UUID(); let image: UIImage; let name: String }
    struct Note: Identifiable { let id = UUID(); let name: String; let path: String; let text: String }

    var busy: Busy?
    var errorText: String?
    var quickLook: OpenedFile?
    var share: OpenedFile?
    var picture: Picture?
    var note: Note?

    @ObservationIgnored private var task: Task<Void, Never>?
    @ObservationIgnored private var tempDir: URL?
    /// Номер текущей загрузки: поздний прогресс, ошибка или результат отменённой не трогают новую.
    @ObservationIgnored private var generation = 0

    func open(path: String, source: FilePreviewSource, client: CentralClient) {
        guard busy == nil else { return }
        // Приватная машина: только превью в памяти (картинки, md); на диск ничего не пишем.
        let isPrivate = client.isPrivateMachine(source.machineId)
        if isPrivate, !FileLinks.isPeekable(path) { errorText = FileLinks.privateMachineMessage; return }
        generation += 1
        let gen = generation
        let name = PreviewPaths.fileName(path)
        busy = Busy(name: name, fraction: nil)
        Haptics.light()
        task = Task { [weak self] in
            guard let self else { return }
            do {
                if FileLinks.isPeekable(path) {
                    do {
                        try await self.peek(path: path, name: name, gen: gen, source: source, client: client)
                    } catch where FileLinks.isTooLargeToPreview(error) {
                        if isPrivate { throw ClientError.rpc(FileLinks.privateMachineMessage) }
                        // Больше потолка `fs.peek` — не ошибка, а обычное скачивание.
                        try await self.download(path: path, name: name, gen: gen, source: source, client: client)
                    }
                } else {
                    try await self.download(path: path, name: name, gen: gen, source: source, client: client)
                }
            } catch is CancellationError {
            } catch {
                if self.generation == gen, !Task.isCancelled { self.errorText = FileLinks.message(for: error, path: path) }
            }
            if self.generation == gen { self.busy = nil }
        }
    }

    /// Отмена освобождает экран сразу: новый тап не ждёт, пока старая загрузка доедет.
    func cancel() {
        generation += 1
        task?.cancel()
        busy = nil
    }

    /// Временная папка прошлого файла уходит, когда лист закрыт или открывается другой.
    func cleanup() {
        if let tempDir { try? FileManager.default.removeItem(at: tempDir) }
        tempDir = nil
    }

    private func peek(path: String, name: String, gen: Int, source: FilePreviewSource, client: CentralClient) async throws {
        let image = PreviewPaths.isImage(path)
        let limit = image ? 16 * 1024 * 1024 : 512 * 1024
        let data: Data
        if let loader = source.loader {
            data = try await loader(path, limit)
        } else {
            data = try await client.peekFile(machineId: source.machineId, cwd: source.cwd, path: path,
                                             maxBytes: limit, clip: !image)
        }
        try Task.checkCancellation()
        if image {
            guard let made = await Task.detached(priority: .utility, operation: { decodePreviewThumbnail(data) }).value else {
                throw ClientError.rpc("not an image")
            }
            guard generation == gen else { throw CancellationError() }
            picture = Picture(image: made, name: name)
        } else {
            let head = String(decoding: data, as: UTF8.self)
            guard generation == gen else { throw CancellationError() }
            note = Note(name: name, path: path, text: data.count >= limit ? head + "\n\n_Показано начало файла._" : head)
        }
    }

    private func download(path: String, name: String, gen: Int, source: FilePreviewSource, client: CentralClient) async throws {
        cleanup()
        // Своя подпапка на каждую загрузку: имена не сталкиваются, а ошибка убирает только свою.
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(FileLinks.downloadDirPrefix(machineId: source.machineId) + UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        // Сразу на учёт: отмена и уход с экрана убирают её и посреди загрузки.
        tempDir = dir
        let url = dir.appendingPathComponent(FileLinks.safeFileName(name))
        do {
            if let loader = source.loader {
                try await loader(path, FileLinks.maxDownloadBytes).write(to: url)
            } else {
                try await client.downloadFile(machineId: source.machineId, cwd: source.cwd, path: path, to: url) { [weak self] done, total in
                    Task { @MainActor in
                        guard let self, self.generation == gen, self.busy != nil else { return }
                        self.busy?.fraction = total > 0 ? Double(done) / Double(total) : nil
                    }
                }
            }
            try Task.checkCancellation()
            guard generation == gen else { throw CancellationError() }
            // Машина могла стать приватной, пока файл ехал: открытый текст не показываем и не храним.
            if source.loader == nil, client.isPrivateMachine(source.machineId) {
                throw ClientError.rpc(FileLinks.privateMachineMessage)
            }
        } catch {
            try? FileManager.default.removeItem(at: dir)
            if tempDir == dir { tempDir = nil }
            throw error
        }
        let file = OpenedFile(url: url)
        if QLPreviewController.canPreview(url as NSURL) { quickLook = file } else { share = file }
    }
}

/// Ловит `ccremote-file:` на экране сессии, показывает прогресс, ошибки и итог.
struct FileLinkOpening: ViewModifier {
    let source: FilePreviewSource?
    @Environment(CentralClient.self) private var client
    @Environment(\.openURL) private var parentOpen
    @State private var model = FileOpenModel()

    func body(content: Content) -> some View {
        content
            .environment(\.openURL, OpenURLAction { url in
                guard let path = FileLinks.path(from: url) else {
                    parentOpen(url)
                    return .handled
                }
                if let source { model.open(path: path, source: source, client: client) }
                return .handled
            })
            .overlay(alignment: .bottom) {
                if let busy = model.busy {
                    FileOpenProgress(busy: busy) { model.cancel() }
                        .padding(.bottom, Theme.s6 * 2)
                        .transition(.opacity)
                }
            }
            .alert("Файл не открыт", isPresented: Binding(
                get: { model.errorText != nil },
                set: { if !$0 { model.errorText = nil } }
            )) {
                Button("Закрыть", role: .cancel) {}
            } message: {
                Text(model.errorText ?? "")
            }
            .fullScreenCover(item: $model.quickLook, onDismiss: { model.cleanup() }) { file in
                QuickLookView(url: file.url).ignoresSafeArea()
            }
            .sheet(item: $model.share, onDismiss: { model.cleanup() }) { file in
                ActivityView(url: file.url).presentationDetents([.medium, .large])
            }
            .fullScreenCover(item: $model.picture) { box in
                FilePreviewImageViewer(image: box.image, title: box.name)
            }
            .sheet(item: $model.note) { note in
                // Лист поверх экрана сам ловит свои ссылки (второй лист с уровня, который уже
                // показывает лист, SwiftUI не выводит) и знает папку сессии для относительных.
                MarkdownPreviewSheet(name: note.name, text: note.text, path: note.path)
                    .environment(\.filePreviewSource, source)
            }
            .onDisappear {
                // Ушли с экрана: загрузка не должна дожить до чужого экрана. Файл под открытым
                // QuickLook/«Поделиться» не трогаем: UIKit мог дать onDisappear и под обложкой.
                model.cancel()
                if model.quickLook == nil, model.share == nil { model.cleanup() }
            }
    }
}

/// То же, но источник берётся из окружения: для листов, которые показывают markdown (превью .md,
/// «О сессии», «Действия») и должны сами ловить тапы по файлам.
struct FileLinksInSheet: ViewModifier {
    @Environment(\.filePreviewSource) private var source
    func body(content: Content) -> some View { content.modifier(FileLinkOpening(source: source)) }
}

private struct FileOpenProgress: View {
    let busy: FileOpenModel.Busy
    let cancel: () -> Void

    var body: some View {
        HStack(spacing: Theme.s3) {
            if let fraction = busy.fraction {
                ProgressView(value: fraction).frame(width: 64)
            } else {
                ProgressView()
            }
            Text(busy.name).font(.mono(Theme.sizeMeta)).lineLimit(1).truncationMode(.middle)
                .foregroundStyle(Theme.text)
            Button("Отмена", action: cancel)
                .font(.ui(Theme.sizeMeta, weight: .medium))
                .foregroundStyle(Theme.linkProse)
        }
        .padding(.horizontal, Theme.s4).padding(.vertical, Theme.s3)
        .background(Theme.chip, in: Capsule())
        .overlay { Capsule().strokeBorder(Theme.rim, lineWidth: 0.5) }
        .frame(maxWidth: 320)
        .accessibilityElement(children: .combine)
        .accessibilityLabel("Загрузка файла \(busy.name)")
        .accessibilityIdentifier("fileOpen.progress")
    }
}

// MARK: - UIKit

/// QuickLook в навигации: «Готово» слева, «Поделиться» справа даёт сам QuickLook.
struct QuickLookView: UIViewControllerRepresentable {
    let url: URL
    @Environment(\.dismiss) private var dismiss

    func makeCoordinator() -> Coordinator { Coordinator(url: url) }

    func makeUIViewController(context: Context) -> UINavigationController {
        let ql = QLPreviewController()
        ql.dataSource = context.coordinator
        ql.navigationItem.leftBarButtonItem = UIBarButtonItem(
            title: "Готово", primaryAction: UIAction { _ in dismiss() })
        return UINavigationController(rootViewController: ql)
    }

    func updateUIViewController(_ controller: UINavigationController, context: Context) {}

    final class Coordinator: NSObject, QLPreviewControllerDataSource {
        let url: URL
        init(url: URL) { self.url = url }
        func numberOfPreviewItems(in controller: QLPreviewController) -> Int { 1 }
        func previewController(_ controller: QLPreviewController, previewItemAt index: Int) -> QLPreviewItem {
            url as NSURL
        }
    }
}

/// Системный лист «Поделиться» для файла, который QuickLook не показывает.
struct ActivityView: UIViewControllerRepresentable {
    let url: URL
    func makeUIViewController(context: Context) -> UIActivityViewController {
        UIActivityViewController(activityItems: [url], applicationActivities: nil)
    }
    func updateUIViewController(_ controller: UIActivityViewController, context: Context) {}
}

// MARK: - Chips

/// Есть ли файл, который назвал ответ: однобайтовое окно `fs.download`. Успех помнится
/// 5 минут, неудача 30 секунд; не больше трёх проб сразу (лента монтирует десятки строк).
@MainActor
final class FileChipProbe {
    static let shared = FileChipProbe()
    private var result: [String: (ok: Bool, at: Date)] = [:]
    private var pending: [String: Task<Bool, Never>] = [:]
    private var active = 0
    private var waiters: [CheckedContinuation<Void, Never>] = []
    private var scope: String?

    /// Помнится окончательное: файл есть — 5 минут, файла нет / папка / вне проекта — 30 секунд
    /// (иначе прокрутка ленты снова шлёт пробы на каждую строку). Таймаут и обрыв не кэшируются.
    func cached(_ id: String) -> Bool? {
        guard let hit = result[id] else { return nil }
        return Date().timeIntervalSince(hit.at) < (hit.ok ? 300 : 30) ? hit.ok : nil
    }

    /// Показывать ли чип. Прячет только «нет файла / папка / вне проекта».
    func check(id: String, scope: String, probe: @escaping @MainActor () async throws -> Void) async -> Bool {
        if self.scope != scope { result.removeAll(); pending.removeAll(); self.scope = scope }
        if let hit = cached(id) { return hit }
        if let task = pending[id] { return await task.value }
        let task = Task<Bool, Never> { [weak self] in
            guard let self else { return false }
            if self.active < 3 { self.active += 1 } else { await withCheckedContinuation { self.waiters.append($0) } }
            defer { if self.waiters.isEmpty { self.active -= 1 } else { self.waiters.removeFirst().resume() } }
            do {
                try await probe()
                if self.scope == scope { self.result[id] = (true, Date()) }
                return true
            } catch {
                guard FileLinks.isMissingFileError(error) else { return true }
                if self.scope == scope { self.result[id] = (false, Date()) }
                return false
            }
        }
        pending[id] = task
        let show = await task.value
        pending[id] = nil
        return show
    }
}

/// Чип файла под ответом (pdf, zip, видео…). Показывает его полоса (`FilePreviewStrip`), когда
/// `FileChipProbe` подтвердил, что файл читается; сам чип только открывает.
struct FileChipItem: View {
    let path: String
    @Environment(\.openURL) private var openURL

    var body: some View {
        Button {
            if let url = FileLinks.url(forPath: path) { openURL(url) }
        } label: {
            HStack(spacing: 6) {
                Image(systemName: "doc").font(.system(size: Theme.sizeSmall, weight: .regular))
                Text(PreviewPaths.fileName(path)).font(.mono(Theme.sizeMeta)).lineLimit(1).truncationMode(.middle)
            }
            .foregroundStyle(Theme.text)
            .padding(.horizontal, Theme.s3).padding(.vertical, 7)
            .background(Theme.chip, in: RoundedRectangle(cornerRadius: Theme.radiusSm, style: .continuous))
        }
        .buttonStyle(.plain)
        .accessibilityLabel("Открыть файл \(PreviewPaths.fileName(path))")
        .accessibilityIdentifier("fileChip")
    }
}
