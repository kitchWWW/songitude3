import SwiftUI

/// Full-screen list of published walks (nearest-first). Downloads on demand; pull down to refresh
/// the catalog; swipe a downloaded walk to uninstall it; tap a creator to open their artist page.
struct WalksBrowserView: View {
    @EnvironmentObject var app: AppState
    /// Closing is driven by the parent's binding rather than @Environment(\.dismiss): inside a
    /// NavigationStack, dismiss() pops the stack when anything is pushed instead of closing the
    /// cover, which made the back button need several taps.
    let onClose: () -> Void

    /// Pushed artist ids. Programmatic rather than NavigationLink so the creator name stays an
    /// inline tap target inside the row instead of taking over the whole row.
    @State private var path: [ArtistRoute] = []
    @State private var showGeoLocked = true
    @State private var showAnywhere = true

    @State private var query = ""
    /// The walks at the place the query names, under their heading ("Near New York"). Nil until
    /// the lookup lands, and when the query names no place.
    @State private var nearby: (heading: String, walks: [RemoteWalk])?
    @State private var lookingUp = false

    private var trimmedQuery: String { query.trimmingCharacters(in: .whitespacesAndNewlines) }

    var body: some View {
        NavigationStack(path: $path) {
            List {
                if let e = app.catalogError {
                    Text(e).font(.footnote).foregroundStyle(.red)
                }

                if app.catalog.loading && app.catalog.walks.isEmpty {
                    HStack { ProgressView(); Text("Loading walks…").foregroundStyle(.secondary) }
                } else if let err = app.catalog.error, app.catalog.walks.isEmpty {
                    VStack(alignment: .leading, spacing: 4) {
                        Text("Couldn't load walks").font(.headline)
                        Text(err).font(.caption).foregroundStyle(.secondary)
                    }
                } else if app.catalog.walks.isEmpty {
                    // There is always something published, so an empty catalog means we couldn't
                    // reach it — not that no walks exist.
                    VStack(alignment: .leading, spacing: 4) {
                        Text("No connection").font(.headline)
                        Text("Songitude needs the internet to find soundwalks. Pull down to try again.")
                            .font(.caption).foregroundStyle(.secondary)
                    }
                } else if !trimmedQuery.isEmpty {
                    searchResults
                } else {
                    walkSection("Geo-Locked", app.catalog.walks.filter { $0.portable != true },
                                isOpen: $showGeoLocked)
                    walkSection("Listen From Anywhere", app.catalog.walks.filter { $0.portable == true },
                                isOpen: $showAnywhere)
                }
            }
            .listStyle(.plain)
            .navigationTitle("Soundwalks")
            .navigationBarTitleDisplayMode(.inline)   // sits beside the back chevron, not below it
            .searchable(text: $query, placement: .navigationBarDrawer(displayMode: .always),
                        prompt: "Walks, artists or places")
            .autocorrectionDisabled()
            .task(id: trimmedQuery) { await lookUpPlace(trimmedQuery) }
            .refreshable { await app.refreshCatalogAsync() }
            .onAppear {
                // Order by distance every time the list opens; the fix lands asynchronously and
                // AppState re-sorts the catalog when it does.
                app.location.requestOneShotFix()
                app.catalog.resort(near: app.location.lastKnownLocation)
            }
            .navigationDestination(for: ArtistRoute.self) { route in
                ArtistPageView(artistId: route.id, fallbackName: route.name, onOpenWalk: open)
            }
            .toolbar {
                // Not a "Done" button — the only way back to the map when you don't pick a walk.
                ToolbarItem(placement: .navigationBarLeading) {
                    Button(action: close) { Image(systemName: "chevron.left") }
                        .accessibilityLabel("Back to the map")
                }
            }
        }
    }

    /// One titled, collapsible group of walks. Hidden entirely when it has nothing in it.
    @ViewBuilder
    private func walkSection(_ title: String, _ walks: [RemoteWalk], isOpen: Binding<Bool>) -> some View {
        if !walks.isEmpty {
            Section {
                if isOpen.wrappedValue {
                    ForEach(walks) { walk in row(walk) }
                }
            } header: {
                CollapsibleHeader(title: title, isOpen: isOpen)
            }
        }
    }

    private func row(_ walk: RemoteWalk) -> some View {
        WalkRow(walk: walk,
                onOpen: { open(walk) },
                onArtist: { path.append(ArtistRoute(id: $0, name: walk.creatorText)) })
            .uninstallSwipeAction(for: walk, app: app)
            .fullWidthSeparator()
            .stableWalkRow(walk, app: app)
    }

    // MARK: Search

    /// Word matches at once, then the walks at the place the query names once the geocoder answers
    /// — below them, so the list grows rather than jumps. A walk found both ways shows only once.
    /// Geo-Locked and Listen From Anywhere give way to one flat list while searching.
    @ViewBuilder
    private var searchResults: some View {
        let byWords = WalkSearch.textMatches(trimmedQuery, in: app.catalog.walks) { w in
            w.artistId.flatMap { app.artists.profile($0)?.name }
        }
        let shown = Set(byWords.map(\.id))
        let byPlace = (nearby?.walks ?? []).filter { !shown.contains($0.id) }

        if !byWords.isEmpty {
            Section { ForEach(byWords) { row($0) } } header: { searchHeader("Matches") }
        }
        if let nearby, !byPlace.isEmpty {
            Section { ForEach(byPlace) { row($0) } } header: { searchHeader(nearby.heading) }
        }
        if byWords.isEmpty && byPlace.isEmpty {
            if lookingUp {
                HStack { ProgressView(); Text("Searching…").foregroundStyle(.secondary) }
            } else {
                Text("No walks match “\(trimmedQuery)”.").foregroundStyle(.secondary)
            }
        }
    }

    private func searchHeader(_ title: String) -> some View {
        Text(title).font(.subheadline.bold()).foregroundStyle(.primary).textCase(nil)
    }

    /// Runs once typing pauses: `.task(id:)` cancels it on the next keystroke, so the geocoder sees
    /// one request per pause rather than one per letter (Apple rate-limits it per app). Two letters
    /// is enough to try, for "LA", "SF" and "DC".
    private func lookUpPlace(_ q: String) async {
        nearby = nil
        guard q.count >= 2 else { lookingUp = false; return }
        lookingUp = true
        try? await Task.sleep(nanoseconds: 600_000_000)
        guard !Task.isCancelled else { return }
        let place = await PlaceSearch.lookUp(q)
        guard !Task.isCancelled else { return }
        if let place {
            let walks = await PlaceSearch.walks(at: place, in: app.catalog.walks)
            guard !Task.isCancelled else { return }
            nearby = (place.heading, walks)
        }
        lookingUp = false
    }

    private func open(_ walk: RemoteWalk) {
        app.openRemote(walk)
        close()     // a download keeps running behind the map's progress banner
    }

    private func close() {
        path.removeAll()   // reopening should start on the list, not a pushed artist page
        onClose()
    }
}

/// Navigation target for an artist page. Carries the walk's creator string so the title reads
/// correctly while the profile is still loading.
struct ArtistRoute: Hashable, Identifiable {
    let id: String
    let name: String
}
