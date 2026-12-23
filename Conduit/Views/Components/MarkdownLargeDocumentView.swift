//
//  MarkdownLargeDocumentView.swift
//  Conduit
//
//  Bounded presentation for messages at or above the large-document
//  threshold. See MarkdownLargeDocument.swift for the measured policy.
//
//  Shape (every stage bounded — nothing here scales with the whole source):
//
//      collapsed:  synchronous render of a ≤16 KB prefix through the
//                  ordinary MarkdownText fast path, plus a banner
//      expanded:   structural parse + chunk plan off the MainActor, then
//                  progressive rendering of ~8 KB chunks — each flow chunk
//                  is a memoized attributed string inside one
//                  SelectableTextView, rich blocks reuse the ordinary block
//                  renderer, and oversized code blocks render as line
//                  slices with off-main highlighting
//

import SwiftUI
import UIKit

/// Entry point used by `MarkdownText` when the source meets the large-
/// document policy. Settled messages open collapsed with a bounded preview;
/// expanding parses the full document off-main and renders it progressively.
///
/// Deliberate UX tradeoff: a streamed response renders uncollapsed while it
/// grows (the user is reading the tail), then adopts this collapsed form
/// once it settles into the transcript — every large message behaves the
/// same way on reopen, and the transcript never carries an eagerly expanded
/// megabyte message.
struct LargeMarkdownDocumentView: View {
    let source: String
    let foregroundStyle: Color
    let usesAccentSurface: Bool
    let gatewayMediaDataURL: ((String) async -> String?)?
    /// MarkdownText's: false for a Markdown file shown as a document.
    var keepsLineBreaks = true

    @Environment(\.chatRowDisclosure) private var disclosure
    @Environment(\.markdownTapsCardsOnly) private var tapsCardsOnly
    @State private var expanded = false

    var body: some View {
        if expanded {
            LargeMarkdownExpandedView(
                source: source,
                foregroundStyle: foregroundStyle,
                usesAccentSurface: usesAccentSurface,
                gatewayMediaDataURL: gatewayMediaDataURL,
                keepsLineBreaks: keepsLineBreaks
            )
        } else {
            collapsedView
        }
    }

    private var collapsedView: some View {
        VStack(alignment: .leading, spacing: 10) {
            // The preview renders synchronously through the ordinary fast
            // path — bounded by policy.previewBytes, so first presentation
            // (session load, history scroll) never parses the full source.
            // Reference-style links defined later in the document stay
            // literal here; the expanded render resolves them message-wide.
            MarkdownText(
                source: Self.previewSource(of: source),
                foregroundStyle: foregroundStyle,
                usesAccentSurface: usesAccentSurface,
                gatewayMediaDataURL: gatewayMediaDataURL,
                mayEndMidBlock: true,
                keepsLineBreaks: keepsLineBreaks
            )

            LargeDocumentBanner(
                byteCount: source.utf8.count,
                usesAccentSurface: usesAccentSurface,
                expand: {
                    disclosure?.willToggle(nil, to: true)
                    expanded = true
                }
            )
            .allowsHitTesting(!tapsCardsOnly)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    /// A ≤previewBytes slice cut at the last blank line inside the window so
    /// the preview ends on a block boundary when possible. The window is
    /// byte-precise (`String.prefix(_:)` counts characters, which would
    /// triple the synchronous preview budget for CJK/emoji text), stepping
    /// back to a whole-character boundary when the byte cut lands mid-
    /// grapheme.
    static func previewSource(of source: String) -> String {
        guard source.utf8.count > MarkdownLargeDocumentPolicy.previewBytes else { return source }
        let utf8 = source.utf8
        var windowEnd: String.Index?
        var offset = MarkdownLargeDocumentPolicy.previewBytes
        while offset > 0 {
            if let byteIndex = utf8.index(utf8.startIndex, offsetBy: offset, limitedBy: utf8.endIndex),
               let characterIndex = String.Index(byteIndex, within: source) {
                windowEnd = characterIndex
                break
            }
            offset -= 1
        }
        guard let end = windowEnd else {
            // Unreachable for real UTF-8 (byte 0 always aligns), kept total.
            return source
        }
        let window = source[..<end]
        if let lastBreak = window.range(of: "\n\n", options: .backwards) {
            return String(source[..<lastBreak.lowerBound])
        }
        return String(window)
    }
}

private struct LargeDocumentBanner: View {
    let byteCount: Int
    let usesAccentSurface: Bool
    let expand: () -> Void

    private var sizeLabel: String {
        ByteCountFormatter.string(fromByteCount: Int64(byteCount), countStyle: .file)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            Label(
                "This message is very large (\(sizeLabel))",
                systemImage: "doc.text.magnifyingglass"
            )
            .scaledFont(.footnote.weight(.semibold))
            .foregroundStyle(usesAccentSurface ? Color.white.opacity(0.86) : .secondary)

            Button(action: expand) {
                Label("Show full message", systemImage: "chevron.down")
                    .scaledFont(.footnote.weight(.semibold))
            }
            .tint(usesAccentSurface ? .white : .conduitAccent)
        }
        .padding(12)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(
            usesAccentSurface ? Color.black.opacity(0.13) : Color.primary.opacity(0.045),
            in: RoundedRectangle(cornerRadius: 13, style: .continuous)
        )
        .overlay {
            RoundedRectangle(cornerRadius: 13, style: .continuous)
                .strokeBorder(
                    usesAccentSurface ? Color.white.opacity(0.24) : Color.secondary.opacity(0.20),
                    lineWidth: 1
                )
        }
    }
}

// MARK: - Preparation

/// The result of the off-main preparation pass. Value types throughout, so
/// the pass is cancellation-safe to hand back; `sourceIdentity` guards
/// against a stale pass populating a changed message.
struct LargeMarkdownPreparedDocument {
    let chunks: [MarkdownLargeChunk]
    /// The message-wide context (used by rich-block subviews that read the
    /// environment default); per-chunk subsets live in `referencesByChunk`.
    let references: MarkdownReferenceContext
    /// Bounded per-chunk reference-definition subsets, so an 8 KB chunk
    /// never drags an arbitrarily large global definition block into its
    /// Foundation parse (see MarkdownReferenceResolver).
    let referencesByChunk: [MarkdownReferenceContext]
    /// Selection descriptors in document order — one synthetic descriptor
    /// per flow chunk, the ordinary per-block descriptors (original `block-N`
    /// ids included) for rich blocks — so cross-chunk selection works
    /// through the shared coordinator exactly like cross-block selection.
    let segmentDescriptors: [MarkdownSelectionSegmentDescriptor]
    /// Selection descriptors for each chunk (flow chunks carry their single
    /// synthetic descriptor; rich chunks carry their block's descriptors).
    let descriptorsByChunk: [[MarkdownSelectionSegmentDescriptor]]
    /// Precomputed bounded pieces for specialized rich blocks (oversized
    /// callouts/columns), keyed by chunk index: the pieces, their per-piece
    /// bounded reference subsets, and their registered selection
    /// descriptors — so no pathological text is ever re-split from `body`,
    /// every piece participates in coordinated selection, and reference
    /// links keep resolving under the bounded-definition policy.
    let specializedByChunk: [Int: LargeSpecializedRichContent]
    /// Web-page units per chunk (diagrams and formulas are chunks of
    /// their own), computed once off the MainActor in `prepare` so the
    /// expanded view's windowing never revalidates SVG blocks on the UI path.
    let webPageUnitsByChunk: [Int]
    let sourceIdentity: String

    /// Routing predicates shared by preparation and the expanded view so a
    /// chunk is specialized in exactly one place.
    static func isSpecializedCallout(_ block: MarkdownBlock) -> Bool {
        if case .callout(_, let text) = block {
            return text.utf8.count > MarkdownLargeDocumentPolicy.largeTextBlockBytes
        }
        return false
    }

    static func isSpecializedColumns(_ block: MarkdownBlock) -> Bool {
        if case .columns(let columns) = block {
            let bytes = columns.reduce(0) { $0 + $1.utf8.count + 4 }
            return bytes > MarkdownLargeDocumentPolicy.largeTextBlockBytes
        }
        return false
    }

    /// String work only — no UIKit — so it runs off the MainActor as a
    /// cooperative child of the caller's task (cancellation stops the pass
    /// between stages instead of wasting a megabyte parse after a switch).
    static func prepare(_ source: String, keepsLineBreaks: Bool = true) async -> LargeMarkdownPreparedDocument? {
        let document = MarkdownParser.parseDocument(source)
        guard !Task.isCancelled else { return nil }
        let chunks = MarkdownLargeChunkPlanner.chunks(for: document.blocks)
        guard !Task.isCancelled else { return nil }

        // Slice the ordinary per-block plan by original block index so rich
        // chunks get exactly the descriptors (and `block-N` ids) their
        // MarkdownBlockView lookups expect.
        let blockPlan = MarkdownSelectionSegmentPlan.descriptors(for: document.blocks)
        var blockRanges: [Range<Int>] = []
        var cursor = 0
        for block in document.blocks {
            let count = MarkdownSelectionSegmentPlan.segmentCount(of: block)
            blockRanges.append(cursor..<(cursor + count))
            cursor += count
        }

        let definitions = MarkdownReferenceResolver.definitions(from: document.references)

        var descriptorsByChunk: [[MarkdownSelectionSegmentDescriptor]] = []
        var all: [MarkdownSelectionSegmentDescriptor] = []
        var specializedByChunk: [Int: LargeSpecializedRichContent] = [:]
        for (chunkIndex, chunk) in chunks.enumerated() {
            switch chunk {
            case .flow(let blocks):
                // A chunk that starts with a list nested under the list
                // ending the chunk before copies on the next line, as an
                // outline does in one view.
                let previousBlock = chunkIndex > 0 ? chunks[chunkIndex - 1].lastBlock : nil
                let inOutline = blocks.first.map { MarkdownProseRun.continuesOutline($0, after: previousBlock) } ?? false
                let descriptor = MarkdownSelectionSegmentDescriptor(
                    id: "lmd-flow-\(chunkIndex)",
                    order: all.count,
                    separatorBefore: all.isEmpty ? "" : (inOutline ? "\n" : "\n\n")
                )
                descriptorsByChunk.append([descriptor])
                all.append(descriptor)
            case .block(let block, let originalIndex):
                // Specialized oversized callouts/columns: precompute the
                // bounded pieces once, with per-piece descriptors that
                // REPLACE the block's own descriptors so registered ids and
                // mounted text views always correspond. Continuation pieces
                // join with an empty separator: the split consumes the
                // whitespace at the cut, so pieces concatenate to the
                // original text exactly.
                if Self.isSpecializedCallout(block), case .callout(let kind, let text) = block {
                    let pieces = MarkdownLargeChunkPlanner.splitText(text) { .paragraph($0) }
                    var pieceBlocks: [[MarkdownBlock]] = []
                    var pieceReferences: [MarkdownReferenceContext] = []
                    var pieceDescriptors: [MarkdownSelectionSegmentDescriptor] = []
                    let originalSeparator = blockPlan[blockRanges[originalIndex]].first?.separatorBefore ?? "\n\n"
                    for (pieceIndex, piece) in pieces.enumerated() {
                        guard case .flow(let blocks) = piece else { continue }
                        pieceBlocks.append(blocks)
                        pieceReferences.append(
                            MarkdownReferenceResolver.subset(for: blocks.map(\.flattenedText).joined(), definitions: definitions)
                                .withLineBreaks(kept: keepsLineBreaks)
                        )
                        pieceDescriptors.append(MarkdownSelectionSegmentDescriptor(
                            id: "lmd-callout-\(chunkIndex)-p\(pieceIndex)",
                            order: all.count,
                            separatorBefore: pieceIndex == 0 ? originalSeparator : ""
                        ))
                        all.append(pieceDescriptors[pieceDescriptors.count - 1])
                    }
                    let content = LargeSpecializedRichContent(
                        kind: .callout(kind: kind),
                        pieceBlocks: pieceBlocks,
                        pieceReferences: pieceReferences,
                        pieceDescriptors: pieceDescriptors
                    )
                    specializedByChunk[chunkIndex] = content
                    descriptorsByChunk.append(pieceDescriptors)
                    continue
                }
                if Self.isSpecializedColumns(block), case .columns(let columns) = block {
                    let originalSeparators = blockPlan[blockRanges[originalIndex]].map(\.separatorBefore)
                    var pieceBlocks: [[MarkdownBlock]] = []
                    var pieceReferences: [MarkdownReferenceContext] = []
                    var pieceDescriptors: [MarkdownSelectionSegmentDescriptor] = []
                    var columnRanges: [Range<Int>] = []
                    for (columnIndex, column) in columns.enumerated() {
                        let pieces = MarkdownLargeChunkPlanner.splitText(column) { .paragraph($0) }
                        let columnSeparator = originalSeparators.indices.contains(columnIndex)
                            ? originalSeparators[columnIndex]
                            : (columnIndex == 0 ? "\n\n" : " | ")
                        let columnStart = pieceBlocks.count
                        for (pieceIndex, piece) in pieces.enumerated() {
                            guard case .flow(let blocks) = piece else { continue }
                            pieceBlocks.append(blocks)
                            pieceReferences.append(
                                MarkdownReferenceResolver.subset(for: blocks.map(\.flattenedText).joined(), definitions: definitions)
                                .withLineBreaks(kept: keepsLineBreaks)
                            )
                            pieceDescriptors.append(MarkdownSelectionSegmentDescriptor(
                                id: "lmd-columns-\(chunkIndex)-c\(columnIndex)-p\(pieceIndex)",
                                order: all.count,
                                separatorBefore: pieceIndex == 0 ? columnSeparator : ""
                            ))
                            all.append(pieceDescriptors[pieceDescriptors.count - 1])
                        }
                        columnRanges.append(columnStart..<pieceBlocks.count)
                    }
                    let content = LargeSpecializedRichContent(
                        kind: .columns(count: columns.count),
                        pieceBlocks: pieceBlocks,
                        pieceReferences: pieceReferences,
                        pieceDescriptors: pieceDescriptors,
                        columnPieceRanges: columnRanges
                    )
                    specializedByChunk[chunkIndex] = content
                    descriptorsByChunk.append(pieceDescriptors)
                    continue
                }

                let range = blockRanges[originalIndex]
                // Rebase the slice's order values onto the running global
                // counter so chunk order and document order agree.
                let base = blockPlan[range].first?.order ?? 0
                let slice = blockPlan[range].map { descriptor in
                    MarkdownSelectionSegmentDescriptor(
                        id: descriptor.id,
                        order: all.count + (descriptor.order - base),
                        separatorBefore: descriptor.separatorBefore
                    )
                }
                descriptorsByChunk.append(slice)
                all.append(contentsOf: slice)
            }
        }
        guard !Task.isCancelled else { return nil }

        // Per-chunk reference subsets from the chunk's own text.
        var referencesByChunk: [MarkdownReferenceContext] = []
        referencesByChunk.reserveCapacity(chunks.count)
        for chunk in chunks {
            referencesByChunk.append(
                MarkdownReferenceResolver.subset(for: chunk.flattenedText, definitions: definitions)
                    .withLineBreaks(kept: keepsLineBreaks)
            )
        }

        let webPageUnitsByChunk = chunks.map { chunk -> Int in
            if case .block(let block, _) = chunk {
                return MarkdownRichContentPolicy.webPageUnits(block)
            }
            return 0
        }

        return LargeMarkdownPreparedDocument(
            chunks: chunks,
            references: document.references.withLineBreaks(kept: keepsLineBreaks),
            referencesByChunk: referencesByChunk,
            segmentDescriptors: all,
            descriptorsByChunk: descriptorsByChunk,
            specializedByChunk: specializedByChunk,
            webPageUnitsByChunk: webPageUnitsByChunk,
            sourceIdentity: Self.identity(of: source, keepsLineBreaks: keepsLineBreaks)
        )
    }

    static func identity(of source: String, keepsLineBreaks: Bool = true) -> String {
        // Hermes' @session links take the chat's name once Conduit lists it.
        // The line-break choice is in it, as in the render cache's key, so a
        // view whose choice changed prepares its plan again.
        "\(source.utf8.count)-\(source.hashValue)-\(HermesSessionReference.titleKey(for: source).hashValue)-\(keepsLineBreaks ? 1 : 0)"
    }
}

/// Text projection of a chunk used for reference-label scanning — every
/// fragment of the chunk that Foundation will parse with the definitions
/// appended.
extension MarkdownLargeChunk {
    var flattenedText: String {
        switch self {
        case .flow(let blocks):
            return blocks.map(\.flattenedText).joined(separator: "\n")
        case .block(let block, _):
            return block.flattenedText
        }
    }
}

extension MarkdownBlock {
    /// All text fragments of the block that inline parsing will see.
    var flattenedText: String {
        switch self {
        case .heading(_, let text), .paragraph(let text): return text
        case .quote(let lines): return lines.map(\.text).joined(separator: "\n")
        case .unorderedList(let items, _), .orderedList(let items, _, _): return items.joined(separator: "\n")
        case .table(let headers, _, let rows):
            return ([headers] + rows).map { $0.joined(separator: " ") }.joined(separator: "\n")
        case .code(_, let source): return source
        case .callout(_, let text): return text
        case .columns(let columns): return columns.joined(separator: "\n")
        case .math(let source): return source
        case .image(let url, let alt): return "\(alt) \(url)"
        case .htmlPreview(let path): return path
        case .desktopCard(let card): return card.source
        case .livePage(let page): return page.id
        case .htmlPage(let html, _): return html
        case .fold(let summary, let body, _): return summary + "\n" + body
        case .divider: return ""
        }
    }
}

/// Precomputed bounded pieces for a specialized rich block (oversized
/// callout or columns): the piece blocks, per-piece bounded reference
/// subsets, and per-piece selection descriptors — all computed once during
/// the off-main preparation, never from `body`.
struct LargeSpecializedRichContent {
    enum Kind {
        case callout(kind: String)
        case columns(count: Int)
    }
    let kind: Kind
    let pieceBlocks: [[MarkdownBlock]]
    let pieceReferences: [MarkdownReferenceContext]
    let pieceDescriptors: [MarkdownSelectionSegmentDescriptor]
    /// For columns: the flat piece arrays sliced per original column.
    let columnPieceRanges: [Range<Int>]?

    var calloutKind: String {
        if case .callout(let kind) = kind { return kind }
        return "note"
    }

    var columnCount: Int {
        if case .columns(let count) = kind { return count }
        return 1
    }

    init(
        kind: Kind,
        pieceBlocks: [[MarkdownBlock]],
        pieceReferences: [MarkdownReferenceContext],
        pieceDescriptors: [MarkdownSelectionSegmentDescriptor],
        columnPieceRanges: [Range<Int>]? = nil
    ) {
        self.kind = kind
        self.pieceBlocks = pieceBlocks
        self.pieceReferences = pieceReferences
        self.pieceDescriptors = pieceDescriptors
        self.columnPieceRanges = columnPieceRanges
    }
}

// MARK: - Expanded document

/// Expanded body: prepare off-main, then render chunks progressively. The
/// initial batch mounts immediately; every further batch requires an
/// explicit Continue action — a plain VStack fires onAppear on insertion
/// rather than on visibility, so any automatic growth would cascade through
/// hundreds of chunks without the user ever scrolling. A batch also ends
/// early at the rich-unit budget's worth of diagrams and formulas, which
/// each draw in their own web page.
struct LargeMarkdownExpandedView: View {
    let source: String
    let foregroundStyle: Color
    let usesAccentSurface: Bool
    let gatewayMediaDataURL: ((String) async -> String?)?
    var keepsLineBreaks = true

    @StateObject private var selectionCoordinator = MarkdownSelectionCoordinator()
    @State private var prepared: LargeMarkdownPreparedDocument?
    /// How many chunks are materialized in the view hierarchy.
    @State private var renderedChunkCount = LargeMarkdownExpandedView.initialChunkBatch

    /// First synchronous batch: enough to fill a screen at typical chunk
    /// heights while keeping per-chunk work in single-digit milliseconds.
    static let initialChunkBatch = 12
    /// Chunks added per explicit Continue action.
    static let continueChunkBatch = 25

    private var sourceIdentity: String {
        LargeMarkdownPreparedDocument.identity(of: source, keepsLineBreaks: keepsLineBreaks)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            if let prepared {
                let pictures = Self.pictureRanges(prepared.chunks)
                ForEach(0..<renderedChunkCount, id: \.self) { index in
                    // Two or more pictures in a row draw as one grid of the
                    // ones mounted (issue 1801), at the first of them.
                    switch MarkdownProseRun.pictureSlot(at: index, in: pictures, shown: 0..<renderedChunkCount) {
                    case .single:
                        chunkView(prepared, chunk: prepared.chunks[index], index: index)
                    case .grid(let range):
                        MarkdownPictureGrid(
                            blocks: range.compactMap { Self.pictureBlock(prepared.chunks[$0]) },
                            gatewayMediaDataURL: gatewayMediaDataURL
                        )
                        .id("\(prepared.sourceIdentity)-\(index)")
                    case .covered:
                        EmptyView()
                    }
                }
                if renderedChunkCount < prepared.chunks.count {
                    progressFooter(remainingCount: prepared.chunks.count - renderedChunkCount)
                }
            } else {
                LargeDocumentPreparingView()
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .environment(\.markdownReferences, prepared?.references ?? .empty)
        .modifier(MarkdownSelectionHost(coordinator: selectionCoordinator))
        .task(id: sourceIdentity) {
            // A changed source must not keep displaying the old prepared
            // document while the replacement prepares: clear state, reset
            // the window, drop any coordinated selection, show Preparing.
            if prepared != nil {
                prepared = nil
                renderedChunkCount = Self.initialChunkBatch
                selectionCoordinator.clearSelection()
            }
            // Nonisolated async → runs on the global executor (a structured
            // child of this task, so cancellation stops the parse instead of
            // merely discarding its result).
            guard let plan = await LargeMarkdownPreparedDocument.prepare(source, keepsLineBreaks: keepsLineBreaks) else { return }
            guard !Task.isCancelled, plan.sourceIdentity == sourceIdentity else { return }
            withAnimation(.easeInOut(duration: 0.15)) {
                prepared = plan
                // Clamped: a large document can legitimately produce fewer
                // chunks than one batch, and chunkView indexes
                // prepared.chunks directly.
                renderedChunkCount = Self.initialWindowCount(webPageUnitsByChunk: plan.webPageUnitsByChunk)
            }
        }
        .onAppear {
            registerSegments()
        }
        .onChange(of: prepared?.sourceIdentity) { _, _ in
            registerSegments()
        }
        .onDisappear {
            selectionCoordinator.clearSelection()
        }
    }

    /// The picture a chunk is, when it is one that can share a grid.
    static func pictureBlock(_ chunk: MarkdownLargeChunk) -> MarkdownBlock? {
        guard case .block(let block, _) = chunk, MarkdownProseRun.isGridPicture(block) else { return nil }
        return block
    }

    /// The runs of two or more pictures among a document's chunks.
    static func pictureRanges(_ chunks: [MarkdownLargeChunk]) -> [Range<Int>] {
        MarkdownProseRun.pictureRanges(flags: chunks.map { pictureBlock($0) != nil })
    }

    private func registerSegments() {
        guard let prepared else { return }
        selectionCoordinator.replaceSegments(prepared.segmentDescriptors, revision: prepared.sourceIdentity)
    }

    @ViewBuilder
    private func chunkView(_ prepared: LargeMarkdownPreparedDocument, chunk: MarkdownLargeChunk, index: Int) -> some View {
        Group {
            switch chunk {
            case .flow(let blocks):
                LargeFlowChunkView(
                    blocks: blocks,
                    references: prepared.referencesByChunk[index],
                    foregroundStyle: foregroundStyle,
                    usesAccentSurface: usesAccentSurface,
                    selectionCoordinator: selectionCoordinator,
                    selectionSegment: prepared.descriptorsByChunk[index].first
                )
            case .block(let block, let originalIndex):
                largeBlockView(
                    block,
                    originalIndex: originalIndex,
                    index: index,
                    prepared: prepared
                )
            }
        }
        .id("\(prepared.sourceIdentity)-\(index)")
    }

    /// Rich-block routing: ordinary blocks reuse the ordinary renderer;
    /// oversized ones get bounded specialized presentations.
    @ViewBuilder
    private func largeBlockView(
        _ block: MarkdownBlock,
        originalIndex: Int,
        index: Int,
        prepared: LargeMarkdownPreparedDocument
    ) -> some View {
        switch block {
        case .table(let headers, let alignments, let rows)
            where MarkdownRichContentPolicy.isComplexTable(headers: headers, rows: rows):
            // Shared structural predicate: a table pages when ITS structure
            // is expensive (rows/cells/bytes), in large mode exactly as in
            // the ordinary path (MarkdownBlockView).
            LargeMarkdownTable(
                headers: headers,
                alignments: alignments,
                rows: rows,
                foregroundStyle: foregroundStyle,
                usesAccentSurface: usesAccentSurface,
                selectionCoordinator: selectionCoordinator,
                blockIndex: originalIndex,
                selectionSegments: prepared.descriptorsByChunk[index]
            )
        case .callout where LargeMarkdownPreparedDocument.isSpecializedCallout(block):
            if let content = prepared.specializedByChunk[index] {
                LargeMarkdownCallout(
                    content: content,
                    calloutKind: content.calloutKind,
                    foregroundStyle: foregroundStyle,
                    usesAccentSurface: usesAccentSurface,
                    selectionCoordinator: selectionCoordinator
                )
            }
        case .columns where LargeMarkdownPreparedDocument.isSpecializedColumns(block):
            if let content = prepared.specializedByChunk[index] {
                LargeMarkdownColumns(
                    content: content,
                    columnCount: content.columnCount,
                    foregroundStyle: foregroundStyle,
                    usesAccentSurface: usesAccentSurface,
                    selectionCoordinator: selectionCoordinator
                )
            }
        default:
            // Ordinary rich blocks reuse the ordinary renderer with their
            // chunk-local reference subset injected. The per-block Mermaid/
            // math/code guards live in MarkdownBlockView now, so they apply
            // identically here and in the ordinary path.
            MarkdownBlockView(
                block: block,
                blockIndex: originalIndex,
                foregroundStyle: foregroundStyle,
                usesAccentSurface: usesAccentSurface,
                gatewayMediaDataURL: gatewayMediaDataURL,
                selectionCoordinator: selectionCoordinator,
                selectionSegments: prepared.descriptorsByChunk[index],
                newestCharacterOpacities: []
            )
            .environment(\.markdownReferences, prepared.referencesByChunk[index])
        }
    }

    /// Read through @State: dynamic, so a button action firing twice before
    /// SwiftUI rebuilds still sees the live document.
    private var preparedWebPageUnits: [Int] {
        prepared?.webPageUnitsByChunk ?? []
    }

    @ViewBuilder
    private func progressFooter(remainingCount: Int) -> some View {
        Button {
            // Clamped to the real total: chunkView indexes prepared.chunks
            // directly, and the remaining chunks can be fewer than a batch.
            renderedChunkCount = Self.nextWindowCount(
                current: renderedChunkCount,
                webPageUnitsByChunk: preparedWebPageUnits
            )
        } label: {
            Label(
                "Continue reading (\(remainingCount) sections left)",
                systemImage: "chevron.down"
            )
            .scaledFont(.footnote.weight(.semibold))
        }
        .tint(usesAccentSurface ? .white : .conduitAccent)
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(.vertical, 4)
    }

    /// Chunks mounted before any Continue action.
    static func initialWindowCount(webPageUnitsByChunk: [Int]) -> Int {
        windowEnd(
            start: 0,
            chunkBatch: initialChunkBatch,
            unitBudget: MarkdownRichContentPolicy.eagerRichUnitBudget,
            webPageUnitsByChunk: webPageUnitsByChunk
        )
    }

    /// Next mounted-chunk count: one batch more, clamped to the document's
    /// chunk count.
    static func nextWindowCount(current: Int, webPageUnitsByChunk: [Int]) -> Int {
        windowEnd(
            start: current,
            chunkBatch: continueChunkBatch,
            unitBudget: MarkdownRichContentPolicy.revealUnitBatch,
            webPageUnitsByChunk: webPageUnitsByChunk
        )
    }

    /// End of a window starting at `start`: up to `chunkBatch` chunks,
    /// stopping before the diagram or formula that would take the window's
    /// web pages past `unitBudget`. Always at least one chunk, so every
    /// Continue action moves on.
    static func windowEnd(
        start: Int,
        chunkBatch: Int,
        unitBudget: Int,
        webPageUnitsByChunk: [Int]
    ) -> Int {
        let total = webPageUnitsByChunk.count
        guard start < total else { return total }
        var end = start
        var units = 0
        while end < total, end - start < chunkBatch {
            let next = webPageUnitsByChunk[end]
            if end > start, next > 0, units + next > unitBudget { break }
            units += next
            end += 1
        }
        return end
    }
}

private struct LargeDocumentPreparingView: View {
    var body: some View {
        HStack(spacing: 8) {
            ProgressView().controlSize(.small)
            Text("Preparing large message…")
                .scaledFont(.footnote)
                .foregroundStyle(.secondary)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(.vertical, 6)
    }
}

// MARK: - Flow chunks

/// Memoizes a flow chunk's attributed string so unrelated body
/// re-evaluations never re-run the Foundation parses. The memo identity is
/// explicit: Dynamic Type category (fonts bake into the string), the
/// selected chat text size (fonts bake into the string — issue #85), and
/// the accent-surface flag (colors bake in).
///
/// Invariant for the remaining inputs: `foregroundStyle` is tied 1:1 to
/// `usesAccentSurface` at every call site (`.primary`/`false` and
/// `.white`/`true` — the same pairing `MarkdownRenderCache` asserts), and
/// the per-chunk reference subset is fixed by the prepared plan. A changed
/// source means a new source identity and therefore new chunk-view ids and
/// fresh boxes, so neither input can change for a surviving box. Large
/// structures are never hashed or serialized on body evaluation.
final class LargeFlowChunkBox {
    private var cachedText: NSAttributedString?
    private var cachedCategory: UIContentSizeCategory?
    private var cachedChatTextSize: ChatTextAppearance?
    private var cachedUsesAccentSurface: Bool?

    @MainActor
    func attributedText(
        blocks: [MarkdownBlock],
        references: MarkdownReferenceContext,
        foregroundStyle: Color,
        usesAccentSurface: Bool,
        contentCategory: UIContentSizeCategory = UIApplication.shared.preferredContentSizeCategory,
        chatTextSize: ChatTextAppearance = .default
    ) -> NSAttributedString? {
        if let cachedText,
           cachedCategory == contentCategory,
           cachedChatTextSize == chatTextSize,
           cachedUsesAccentSurface == usesAccentSurface {
            return cachedText
        }
        let text = MarkdownSelectionFormatter.attributedText(
            for: blocks,
            references: references,
            foregroundStyle: foregroundStyle,
            usesAccentSurface: usesAccentSurface,
            newestCharacterOpacities: [],
            chatTextSize: chatTextSize
        )
        cachedText = text
        cachedCategory = contentCategory
        cachedChatTextSize = chatTextSize
        cachedUsesAccentSurface = usesAccentSurface
        return text
    }
}

/// One bounded flow chunk: a single selectable attributed string (the same
/// formatter the ordinary fast path uses) registered with the shared
/// coordinator under its chunk descriptor. Selection is native within the
/// chunk and coordinator-driven across chunks. The Dynamic Type category
/// arrives from the SwiftUI environment so text-size changes rebuild the
/// memoized string.
struct LargeFlowChunkView: View {
    let blocks: [MarkdownBlock]
    let references: MarkdownReferenceContext
    let foregroundStyle: Color
    let usesAccentSurface: Bool
    let selectionCoordinator: MarkdownSelectionCoordinator?
    let selectionSegment: MarkdownSelectionSegmentDescriptor?

    @Environment(\.sizeCategory) private var sizeCategory
    @Environment(\.chatTextSize) private var chatTextSize

    /// Per-view memo box: identity comes from the enclosing ForEach index
    /// (keyed by source identity), so it survives re-evaluations and dies
    /// with the chunk when the source changes.
    @State private var box = LargeFlowChunkBox()

    var body: some View {
        if let attributed = box.attributedText(
            blocks: blocks,
            references: references,
            foregroundStyle: foregroundStyle,
            usesAccentSurface: usesAccentSurface,
            contentCategory: UIContentSizeCategory(sizeCategory),
            chatTextSize: chatTextSize
        ) {
            SelectableTextView(
                attributedText: attributed,
                font: ChatTypography.font(for: .body, appearance: chatTextSize),
                textColor: usesAccentSurface ? .white : UIColor(foregroundStyle),
                lineSpacing: 4,
                linkColor: usesAccentSurface ? .white : .link,
                selectionCoordinator: selectionCoordinator,
                selectionSegment: selectionSegment,
                // Lists and quotes carry their hanging indents.
                keepsParagraphStyles: true
            )
            .frame(maxWidth: .infinity, alignment: .leading)
        } else {
            // Unreachable for planner-produced flow chunks (they contain
            // only selectable flow blocks); kept total for safety.
            EmptyView()
        }
    }
}

// MARK: - Large textual rich blocks

/// A callout whose body exceeds the text-block budget, reprojected into
/// bounded inner pieces (each ≤ the chunk target) rendered inside the same
/// callout chrome. Every piece is selectable and Copy Response still uses
/// the complete message.
struct LargeMarkdownCallout: View {
    /// Precomputed pieces — never re-split from `body` (the preparation
    /// stage owns that work).
    let content: LargeSpecializedRichContent
    let calloutKind: String
    let foregroundStyle: Color
    let usesAccentSurface: Bool
    let selectionCoordinator: MarkdownSelectionCoordinator?

    private var detail: (title: String, icon: String, color: Color) {
        switch calloutKind.lowercased() {
        case "tip", "hint": (AppLocalization.string("Tip", table: .chat), "lightbulb.fill", .green)
        case "warning", "caution": (AppLocalization.string("Warning"), "exclamationmark.triangle.fill", .orange)
        case "danger", "error": (AppLocalization.string("Important", table: .chat), "exclamationmark.octagon.fill", .red)
        case "important": (AppLocalization.string("Important", table: .chat), "exclamationmark.circle.fill", .purple)
        default: (AppLocalization.string("Note"), "info.circle.fill", .blue)
        }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            Label(detail.title, systemImage: detail.icon)
                .scaledFont(.caption.weight(.bold))
                .foregroundStyle(detail.color)
            ForEach(Array(content.pieceBlocks.enumerated()), id: \.offset) { index, blocks in
                LargeFlowChunkView(
                    blocks: blocks,
                    references: content.pieceReferences[index],
                    foregroundStyle: foregroundStyle,
                    usesAccentSurface: usesAccentSurface,
                    selectionCoordinator: selectionCoordinator,
                    selectionSegment: content.pieceDescriptors[index]
                )
            }
        }
        .padding(12)
        .background(detail.color.opacity(0.10), in: RoundedRectangle(cornerRadius: 13, style: .continuous))
        .overlay {
            RoundedRectangle(cornerRadius: 13, style: .continuous)
                .strokeBorder(detail.color.opacity(0.28), lineWidth: 1)
        }
    }
}

/// Columns whose combined size exceeds the text-block budget, reprojected
/// per column into bounded pieces. The HStack chrome is preserved; each
/// piece renders through the ordinary small path.
struct LargeMarkdownColumns: View {
    /// Precomputed column-major pieces — never re-split from `body`.
    let content: LargeSpecializedRichContent
    let columnCount: Int
    let foregroundStyle: Color
    let usesAccentSurface: Bool
    let selectionCoordinator: MarkdownSelectionCoordinator?

    var body: some View {
        HStack(alignment: .top, spacing: 0) {
            ForEach(0..<columnCount, id: \.self) { column in
                VStack(alignment: .leading, spacing: 6) {
                    // The flat prepared pieces are column-major; each column
                    // renders exactly its own slice.
                    let pieceRange = content.columnPieceRanges?.indices.contains(column) == true
                        ? content.columnPieceRanges![column]
                        : 0..<content.pieceBlocks.count
                    ForEach(Array(pieceRange), id: \.self) { index in
                        LargeFlowChunkView(
                            blocks: content.pieceBlocks[index],
                            references: content.pieceReferences[index],
                            foregroundStyle: foregroundStyle,
                            usesAccentSurface: usesAccentSurface,
                            selectionCoordinator: selectionCoordinator,
                            selectionSegment: content.pieceDescriptors[index]
                        )
                    }
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(12)
                if column < columnCount - 1 {
                    Divider().overlay(usesAccentSurface ? Color.white.opacity(0.24) : Color.secondary.opacity(0.20))
                }
            }
        }
        .background(
            usesAccentSurface ? Color.black.opacity(0.13) : Color.primary.opacity(0.04),
            in: RoundedRectangle(cornerRadius: 13, style: .continuous)
        )
        .overlay {
            RoundedRectangle(cornerRadius: 13, style: .continuous)
                .strokeBorder(usesAccentSurface ? Color.white.opacity(0.26) : Color.secondary.opacity(0.20), lineWidth: 1)
        }
    }
}

// MARK: - Large code blocks

/// Code at or above `codeBlockThresholdBytes` (highlighting measured 67 ms
/// at 50 KB and 1.5 s at 1 MB): a bounded preview first; expanded, the
/// source renders as slices bounded by BOTH a line ceiling and a UTF-8 byte
/// ceiling (a 1 MB single-line blob is as pathological as 25 K normal
/// lines), with highlighting computed off the MainActor and swapped in per
/// slice. Copy always uses the complete source.
struct LargeCodeBlockView: View {
    @ObservedObject var appLanguage = AppLanguageStore.shared
    let source: String
    let language: String
    let usesAccentSurface: Bool

    @Environment(\.chatRowDisclosure) private var disclosure
    @State private var expanded = false
    @State private var copied = false
    @State private var slices: LargeCodeBlockResult<[String]>?
    /// (hasMoreLines, lineCount) computed once per source off-main; whole-block
    /// scans must not run per body evaluation.
    @State private var lineStats: LargeCodeBlockResult<(hasMore: Bool, count: Int)>?

    /// `expanded` starts the block open, as if Show all had been tapped.
    init(source: String, language: String, usesAccentSurface: Bool, expanded: Bool = false) {
        self.source = source
        self.language = language
        self.usesAccentSurface = usesAccentSurface
        _expanded = State(initialValue: expanded)
    }

    private var normalizedLanguage: String { MarkdownLanguage.normalized(language) }

    var body: some View {
        let sourceIdentity = LargeCodeBlockResult<Void>.sourceIdentity(of: source)
        VStack(alignment: .leading, spacing: 0) {
            header
            ScrollView(.horizontal, showsIndicators: false) {
                VStack(alignment: .leading, spacing: 0) {
                    // While a changed source is re-sliced the previous slices
                    // stay up rather than collapsing to the preview.
                    if let slices = slices?.value {
                        ForEach(0..<slices.count, id: \.self) { index in
                            LargeCodeSliceView(
                                source: slices[index],
                                language: normalizedLanguage,
                                usesAccentSurface: usesAccentSurface
                            )
                        }
                    } else {
                        // The preview renders ONE bounded piece — up to
                        // `codePreviewLineCount` lines AND `codePreviewBytes`
                        // bytes — via the early-exiting preview slicer, so
                        // `body` never walks the whole block.
                        LargeCodeSliceView(
                            source: MarkdownCodeSlicer.firstSlice(
                                source,
                                maxLines: MarkdownLargeDocumentPolicy.codePreviewLineCount,
                                maxBytes: MarkdownLargeDocumentPolicy.codePreviewBytes
                            ),
                            language: normalizedLanguage,
                            usesAccentSurface: usesAccentSurface
                        )
                        if lineStats?.value.hasMore == true {
                            Button {
                                disclosure?.willToggle(nil, to: true)
                                withAnimation(.easeInOut(duration: 0.15)) { expanded = true }
                            } label: {
                                Label("Show all \(lineStats?.value.count ?? 0) lines", systemImage: "chevron.down")
                                    .scaledFont(.caption.weight(.semibold))
                            }
                            .tint(usesAccentSurface ? .white : .conduitAccent)
                            .padding(.top, 8)
                        }
                    }
                }
                .padding(12)
            }
        }
        .background(
            usesAccentSurface ? Color.black.opacity(0.24) : Color.primary.opacity(0.055),
            in: RoundedRectangle(cornerRadius: 13, style: .continuous)
        )
        .overlay {
            RoundedRectangle(cornerRadius: 13, style: .continuous)
                .strokeBorder(
                    usesAccentSurface ? Color.white.opacity(0.28) : Color.secondary.opacity(0.20),
                    lineWidth: 1
                )
        }
        .task(id: "stats-\(sourceIdentity)") {
            // One whole-block scan per source, off the MainActor and
            // cancellation cooperative with this view's lifecycle. A block in
            // the streaming tail keeps this view while its source grows, so a
            // result is only reused for the source it was computed from.
            guard lineStats?.needsRecompute(for: sourceIdentity) ?? true else { return }
            let currentSource = source
            let stats = await MarkdownCodeSlicer.lineStats(
                source: currentSource,
                previewLineBudget: MarkdownLargeDocumentPolicy.codePreviewLineCount,
                previewByteBudget: MarkdownLargeDocumentPolicy.codePreviewBytes
            )
            guard !Task.isCancelled else { return }
            lineStats = LargeCodeBlockResult(sourceIdentity: sourceIdentity, value: stats)
        }
        .task(id: expanded ? "full-\(sourceIdentity)" : "preview") {
            guard expanded, slices?.needsRecompute(for: sourceIdentity) ?? true else { return }
            let currentSource = source
            let maxLines = MarkdownLargeDocumentPolicy.codeSliceLineCount
            let maxBytes = MarkdownLargeDocumentPolicy.codeSliceBytes
            let result = await MarkdownCodeSlicer.sliceAsync(
                currentSource,
                maxLines: maxLines,
                maxBytes: maxBytes
            )
            guard !Task.isCancelled, expanded, let result else { return }
            slices = LargeCodeBlockResult(sourceIdentity: sourceIdentity, value: result)
        }
    }

    private var header: some View {
        HStack {
            Text(normalizedLanguage == "plain" ? AppLocalization.string("Code", table: .chat) : normalizedLanguage)
                .scaledFont(.caption2.monospaced().weight(.semibold))
                .foregroundStyle(usesAccentSurface ? Color.white.opacity(0.86) : .secondary)
            Spacer()
            Button {
                UIPasteboard.general.string = source
                Haptics.light()
                copied = true
                Task {
                    try? await Task.sleep(for: .seconds(1.4))
                    guard !Task.isCancelled else { return }
                    copied = false
                }
            } label: {
                Label(copied ? AppLocalization.string("Copied") : AppLocalization.string("Copy"), systemImage: copied ? "checkmark" : "doc.on.doc")
                    .scaledFont(.caption2.weight(.semibold))
            }
            .tint(usesAccentSurface ? .white : .conduitAccent)
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 8)
        .background(usesAccentSurface ? Color.black.opacity(0.28) : Color.primary.opacity(0.055))
    }
}

/// A whole-block result of `LargeCodeBlockView` (line statistics, expanded
/// slices) kept with the source it was computed from, so a changed source —
/// a block still streaming in, or an edit of the same length — is computed
/// again instead of keeping the first result.
struct LargeCodeBlockResult<Value> {
    let sourceIdentity: String
    let value: Value

    static func sourceIdentity(of source: String) -> String {
        "\(source.utf8.count)-\(source.hashValue)"
    }

    func needsRecompute(for sourceIdentity: String) -> Bool {
        self.sourceIdentity != sourceIdentity
    }
}

/// Stable identity for a large-code slice's highlight+presentation pass.
/// Extracted so the cache-invalidation contract is unit-testable: a chat
/// text-size change MUST produce a different identity (the highlighted
/// attributed string bakes the pass's default font in when bridged), while
/// everything else staying equal keeps the previous identity.
enum LargeCodeSliceIdentity {
    static func identity(
        source: String,
        sizeCategory: ContentSizeCategory,
        chatTextSize: ChatTextAppearance
    ) -> String {
        "\(source.hashValue)-\(sizeCategory)-chat:\(chatTextSize.cacheIdentity)"
    }
}

/// One large-code slice's highlighted result together with the slice
/// identity it was produced under. A typography/source identity change
/// invalidates the stored highlighted result immediately (issue #85 review
/// fix): its baked font attributes belong to the old size, so the view must
/// fall back to plain text at the new font while the replacement highlight
/// pass runs — an old-size highlighted string must never stay mounted
/// during the transition.
///
/// Deliberately a VALUE type: the view holds it in `@State`, and SwiftUI
/// only observes writes through the state wrapper — a reference type
/// mutated in place would never trigger the swap-in/invalidation renders.
struct LargeCodeSliceHighlightState {
    private(set) var highlighted: NSAttributedString?
    /// The slice identity the currently stored result belongs to.
    private(set) var displayedIdentity: String?

    /// Invalidates the stored highlighted result when the slice identity
    /// changed. Returns true when a stored result was invalidated.
    @discardableResult
    mutating func invalidateIfIdentityChanged(to newIdentity: String) -> Bool {
        guard displayedIdentity != newIdentity else { return false }
        displayedIdentity = newIdentity
        guard highlighted != nil else { return false }
        highlighted = nil
        return true
    }

    /// Convergence + record for a completed highlight pass in ONE mutation
    /// (one `@State` write → one render): syncs the tracked identity to the
    /// completed pass and stores the result. The view's live
    /// `sliceIdentity == passIdentity` guard is the outer stale protection;
    /// a pass that lost an identity race is cancelled or refused before
    /// reaching here.
    mutating func syncAndStore(_ text: NSAttributedString, passIdentity: String) {
        invalidateIfIdentityChanged(to: passIdentity)
        highlighted = text
    }

    /// The highlighted result eligible for display under `identity` — nil
    /// unless the stored result belongs to EXACTLY that identity. This is
    /// the render-time final guard: between an identity change and the
    /// `onChange` invalidation there is one body evaluation where the
    /// stored result still carries the previous identity, and it must
    /// never be mounted under the new one (the view renders the plain
    /// path at the current font instead).
    func highlightedText(for identity: String) -> NSAttributedString? {
        displayedIdentity == identity ? highlighted : nil
    }
}

/// One bounded slice of a large code block: plain monospaced text
/// immediately, tokenized highlighting swapped in when the off-main pass
/// completes. Each slice is independently selectable.
private struct LargeCodeSliceView: View {
    let source: String
    let language: String
    let usesAccentSurface: Bool
    var maximumNumberOfLines: Int = 0

    @State private var highlightState = LargeCodeSliceHighlightState()
    @Environment(\.sizeCategory) private var sizeCategory
    @Environment(\.chatTextSize) private var chatTextSize

    private var font: UIFont {
        ChatTypography.font(for: .blockCode, appearance: chatTextSize)
    }

    private var sliceIdentity: String {
        LargeCodeSliceIdentity.identity(
            source: source,
            sizeCategory: sizeCategory,
            chatTextSize: chatTextSize
        )
    }

    var body: some View {
        Group {
            // Render-time final guard: the highlighted attributed string is
            // mounted ONLY while its recorded identity exactly matches the
            // live sliceIdentity. In the one body evaluation between an
            // identity change and onChange delivery, the mismatch routes to
            // the plain-text path at the current font instead.
            if let highlighted = highlightState.highlightedText(for: sliceIdentity) {
                SelectableTextView(
                    attributedText: highlighted,
                    font: font,
                    textColor: .label,
                    lineSpacing: 3,
                    wrapsLines: false
                )
            } else {
                SelectableTextView(
                    text: source,
                    font: font,
                    textColor: usesAccentSurface ? UIColor.white.withAlphaComponent(0.96) : .label,
                    lineSpacing: 3,
                    maximumNumberOfLines: maximumNumberOfLines,
                    wrapsLines: false
                )
            }
        }
        // A typography/source identity change must never keep the previous
        // highlighted attributed string mounted: clear it synchronously so
        // the plain path renders at the new font while highlighting
        // recomputes.
        .onChange(of: sliceIdentity) { _, newIdentity in
            highlightState.invalidateIfIdentityChanged(to: newIdentity)
        }
        .task(id: sliceIdentity) {
            // Accent-surface (user-bubble) code never highlights, matching
            // the ordinary ChatCodeBlock behavior.
            guard !usesAccentSurface, !source.isEmpty else { return }
            let currentSource = source
            let currentLanguage = language
            let currentFont = font
            // Snapshot the identity the pass started under. The authoritative
            // staleness protections are `.task(id:)` cancellation (fires on
            // any identity change) and the synchronous `onChange`
            // invalidation above; the snapshot comparison plus the
            // MainActor-confined continuation keep the record path to a
            // single turn, auditable in one place.
            let passIdentity = sliceIdentity
            let highlightedResult = await SyntaxHighlighter.highlightAsync(
                currentSource,
                language: currentLanguage
            )
            // Everything from here on runs on the main actor (the .task
            // closure inherits this MainActor view's context), so the state
            // write below is a single main-actor mutation.
            // The empty-result check is defensive (a non-empty source always
            // yields a non-empty result today); an empty outcome falls back
            // to the plain path instead of mounting an empty text view.
            guard !Task.isCancelled, sliceIdentity == passIdentity,
                  !highlightedResult.characters.isEmpty else { return }
            // Convergence + record in one state write (see syncAndStore).
            let bridged = SelectableTextView.bridge(
                highlightedResult,
                defaultFont: currentFont,
                defaultColor: .label,
                linkColor: .link
            )
            highlightState.syncAndStore(bridged, passIdentity: passIdentity)
        }
    }
}

// MARK: - Off-main helpers

extension MarkdownCodeSlicer {
    /// Cancellation-cooperative slicing for the expanded presentation: runs
    /// off the MainActor as a structured child of the caller and returns
    /// nil when cancelled mid-walk.
    static func sliceAsync(_ source: String, maxLines: Int, maxBytes: Int) async -> [String]? {
        await Task.yield()
        guard !Task.isCancelled else { return nil }
        // The synchronous walk over a megabyte is tens of milliseconds —
        // bounded — so a start-check plus the yield is proportionate; the
        // result is discarded anyway if the caller was cancelled.
        return slice(source, maxLines: maxLines, maxBytes: maxBytes)
    }

    /// One-time line statistics for the preview affordance. `hasMore` is
    /// true when either ceiling (lines or bytes) leaves content unpreviewed.
    static func lineStats(source: String, previewLineBudget: Int, previewByteBudget: Int) async -> (hasMore: Bool, count: Int) {
        await Task.yield()
        // Bytes, not Characters: faster on every streamed update, and "\r\n"
        // is one Character that never equals "\n".
        var newlines = 0
        for byte in source.utf8 where byte == 0x0A { newlines += 1 }
        let hasMore = newlines >= previewLineBudget || source.utf8.count > previewByteBudget
        return (hasMore, newlines + 1)
    }
}

extension SyntaxHighlighter {
    /// Off-main, cancellation-checked entry for large-slice highlighting.
    static func highlightAsync(_ source: String, language: String) async -> AttributedString {
        await Task.yield()
        guard !Task.isCancelled else { return AttributedString(source) }
        return highlight(source, language: language)
    }
}
