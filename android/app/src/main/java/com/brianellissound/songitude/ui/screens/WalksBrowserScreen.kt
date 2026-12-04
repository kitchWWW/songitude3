package com.brianellissound.songitude.ui.screens

import androidx.activity.compose.BackHandler
import androidx.compose.foundation.clickable
import androidx.compose.foundation.layout.*
import androidx.compose.foundation.text.KeyboardActions
import androidx.compose.foundation.text.KeyboardOptions
import androidx.compose.foundation.lazy.LazyColumn
import androidx.compose.foundation.lazy.items
import androidx.compose.foundation.shape.RoundedCornerShape
import androidx.compose.material.icons.Icons
import androidx.compose.material.icons.automirrored.filled.ArrowBack
import androidx.compose.material.icons.automirrored.filled.KeyboardArrowRight
import androidx.compose.material.icons.filled.Close
import androidx.compose.material.icons.filled.Delete
import androidx.compose.material.icons.filled.ExpandLess
import androidx.compose.material.icons.filled.ExpandMore
import androidx.compose.material.icons.filled.PlayCircleOutline
import androidx.compose.material.icons.filled.Search
import androidx.compose.material3.*
import androidx.compose.runtime.*
import androidx.compose.runtime.saveable.rememberSaveable
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.draw.clip
import androidx.compose.ui.layout.ContentScale
import androidx.compose.ui.platform.LocalContext
import androidx.compose.ui.platform.LocalFocusManager
import androidx.compose.ui.text.font.FontWeight
import androidx.compose.ui.text.input.ImeAction
import androidx.compose.ui.unit.dp
import coil.compose.AsyncImage
import com.brianellissound.songitude.AppState
import com.brianellissound.songitude.data.PlaceSearch
import com.brianellissound.songitude.data.RemoteWalk
import com.brianellissound.songitude.data.WalkSearch
import com.brianellissound.songitude.ui.WalkRow
import kotlinx.coroutines.delay
import kotlin.math.roundToInt

/**
 * Full-screen list of published walks, nearest-first. Downloads on demand; pull to refresh; a
 * downloaded walk can be uninstalled; tapping a creator opens their artist page.
 *
 * Ported from ios/.../Views/WalksBrowserView.swift, including the two collapsible sections — the
 * "Listen From Anywhere" group is what lets a walk be heard away from where it was composed.
 */
@OptIn(ExperimentalMaterial3Api::class)
@Composable
fun WalksBrowserScreen(
    app: AppState,
    onClose: () -> Unit,
    onOpenArtist: (String, String) -> Unit,
) {
    val walks by app.walks.collectAsState()
    val loading by app.catalogLoading.collectAsState()
    val error by app.catalogError.collectAsState()
    val here by app.location.location.collectAsState()
    val artists by app.artists.collectAsState()
    val context = LocalContext.current

    var showGeoLocked by remember { mutableStateOf(true) }
    var showAnywhere by remember { mutableStateOf(true) }

    var query by rememberSaveable { mutableStateOf("") }
    val trimmed = query.trim()
    /** The walks at the place the query names, under their heading ("Near New York"). Null until
     *  the lookup lands, and when the query names no place. */
    var nearby by remember { mutableStateOf<Pair<String, List<RemoteWalk>>?>(null) }
    var lookingUp by remember { mutableStateOf(false) }

    LaunchedEffect(Unit) {
        // Order by distance every time the list opens; the fix lands asynchronously and AppState
        // re-sorts the catalog when it does.
        app.location.requestOneShotFix()
    }

    // Runs once typing pauses: a new key cancels it, so the geocoder sees one request per pause
    // rather than one per letter. Two letters is enough to try, for "LA", "SF" and "DC". Same
    // timing as iOS's `lookUpPlace`.
    LaunchedEffect(trimmed) {
        nearby = null
        if (trimmed.length < 2) { lookingUp = false; return@LaunchedEffect }
        lookingUp = true
        delay(600)
        nearby = PlaceSearch.lookUp(context, trimmed)?.let { place ->
            place.heading to PlaceSearch.walksAt(context, place, app.walks.value)
        }
        lookingUp = false
    }

    // Back clears a search before it leaves the list, as Cancel does on iOS.
    BackHandler(enabled = query.isNotEmpty()) { query = "" }

    Scaffold(
        topBar = {
            Column {
                TopAppBar(
                    title = { Text("Soundwalks") },
                    navigationIcon = {
                        IconButton(onClick = onClose) {
                            Icon(Icons.AutoMirrored.Filled.ArrowBack, contentDescription = "Back to the map")
                        }
                    },
                )
                SearchField(query, onQueryChange = { query = it })
            }
        },
    ) { padding ->
        LazyColumn(Modifier.padding(padding).fillMaxSize()) {
            if (loading && walks.isEmpty()) {
                item {
                    Row(
                        Modifier.fillMaxWidth().padding(24.dp),
                        verticalAlignment = Alignment.CenterVertically,
                        horizontalArrangement = Arrangement.spacedBy(12.dp),
                    ) {
                        CircularProgressIndicator(Modifier.size(20.dp), strokeWidth = 2.dp)
                        Text("Loading walks…", color = MaterialTheme.colorScheme.onSurface.copy(alpha = 0.7f))
                    }
                }
            } else if (walks.isEmpty()) {
                item {
                    Column(Modifier.padding(24.dp)) {
                        // There is always something published, so an empty catalog means we couldn't
                        // reach it — not that no walks exist.
                        Text("No connection", style = MaterialTheme.typography.titleMedium)
                        Spacer(Modifier.height(4.dp))
                        Text(
                            error ?: "Songitude needs the internet to find soundwalks. Pull down to try again.",
                            style = MaterialTheme.typography.bodySmall,
                            color = MaterialTheme.colorScheme.onSurface.copy(alpha = 0.7f),
                        )
                        Spacer(Modifier.height(12.dp))
                        Button(onClick = { app.refreshCatalog() }) { Text("Try again") }
                    }
                }
            } else if (trimmed.isNotEmpty()) {
                // Word matches at once, then the walks at the place the query names once the
                // geocoder answers — below them, so the list grows rather than jumps. A walk found
                // both ways shows only once. The two sections give way to one flat list.
                val byWords = WalkSearch.textMatches(trimmed, walks) { w -> w.artistId?.let { artists[it]?.name } }
                val shown = byWords.mapTo(HashSet()) { it.id }
                val byPlace = nearby?.second.orEmpty().filter { it.id !in shown }

                if (byWords.isNotEmpty()) {
                    item { SectionHeader("Matches") }
                    items(byWords, key = { it.id }) { w ->
                        WalkRow(w, app, here,
                            onOpen = { app.openRemote(w); onClose() },
                            onArtist = { id -> onOpenArtist(id, w.creatorText) })
                    }
                }
                if (byPlace.isNotEmpty()) {
                    item { SectionHeader(nearby!!.first) }
                    items(byPlace, key = { it.id }) { w ->
                        WalkRow(w, app, here,
                            onOpen = { app.openRemote(w); onClose() },
                            onArtist = { id -> onOpenArtist(id, w.creatorText) })
                    }
                }
                if (byWords.isEmpty() && byPlace.isEmpty()) item {
                    Row(
                        Modifier.fillMaxWidth().padding(24.dp),
                        verticalAlignment = Alignment.CenterVertically,
                        horizontalArrangement = Arrangement.spacedBy(12.dp),
                    ) {
                        if (lookingUp) {
                            CircularProgressIndicator(Modifier.size(20.dp), strokeWidth = 2.dp)
                            Text("Searching…", color = MaterialTheme.colorScheme.onSurface.copy(alpha = 0.7f))
                        } else {
                            Text("No walks match “$trimmed”.", color = MaterialTheme.colorScheme.onSurface.copy(alpha = 0.7f))
                        }
                    }
                }
            } else {
                val geo = walks.filter { it.portable != true }
                val anywhere = walks.filter { it.portable == true }

                if (geo.isNotEmpty()) {
                    item { CollapsibleHeader("Geo-Locked", showGeoLocked) { showGeoLocked = !showGeoLocked } }
                    if (showGeoLocked) items(geo, key = { it.id }) { w ->
                        WalkRow(w, app, here,
                            onOpen = { app.openRemote(w); onClose() },
                            onArtist = { id -> onOpenArtist(id, w.creatorText) })
                    }
                }
                if (anywhere.isNotEmpty()) {
                    item { CollapsibleHeader("Listen From Anywhere", showAnywhere) { showAnywhere = !showAnywhere } }
                    if (showAnywhere) items(anywhere, key = { it.id }) { w ->
                        WalkRow(w, app, here,
                            onOpen = { app.openRemote(w); onClose() },
                            onArtist = { id -> onOpenArtist(id, w.creatorText) })
                    }
                }
            }
        }
    }
}

/** Always visible under the title, like iOS's `.searchable(... displayMode: .always)`. */
@Composable
private fun SearchField(query: String, onQueryChange: (String) -> Unit) {
    val focus = LocalFocusManager.current
    OutlinedTextField(
        value = query,
        onValueChange = onQueryChange,
        modifier = Modifier.fillMaxWidth().padding(horizontal = 16.dp, vertical = 4.dp),
        placeholder = { Text("Walks, artists or places") },
        leadingIcon = { Icon(Icons.Filled.Search, contentDescription = null) },
        trailingIcon = {
            if (query.isNotEmpty()) IconButton(onClick = { onQueryChange("") }) {
                Icon(Icons.Filled.Close, contentDescription = "Clear search")
            }
        },
        singleLine = true,
        shape = RoundedCornerShape(28.dp),
        keyboardOptions = KeyboardOptions(imeAction = ImeAction.Search),
        // Results are already live; the key just puts the keyboard away so they can be seen.
        keyboardActions = KeyboardActions(onSearch = { focus.clearFocus() }),
    )
}

/** A search section's title: the same type as [CollapsibleHeader], without the toggle. */
@Composable
private fun SectionHeader(title: String) {
    Text(
        title,
        Modifier.fillMaxWidth().padding(horizontal = 16.dp, vertical = 10.dp),
        style = MaterialTheme.typography.labelLarge,
        color = MaterialTheme.colorScheme.onSurface.copy(alpha = 0.6f),
    )
}

@Composable
private fun CollapsibleHeader(title: String, isOpen: Boolean, onToggle: () -> Unit) {
    Row(
        Modifier.fillMaxWidth().clickable(onClick = onToggle).padding(horizontal = 16.dp, vertical = 10.dp),
        verticalAlignment = Alignment.CenterVertically,
    ) {
        Text(
            title,
            style = MaterialTheme.typography.labelLarge,
            color = MaterialTheme.colorScheme.onSurface.copy(alpha = 0.6f),
        )
        Spacer(Modifier.weight(1f))
        Icon(
            if (isOpen) Icons.Filled.ExpandLess else Icons.Filled.ExpandMore,
            contentDescription = null,
            tint = MaterialTheme.colorScheme.onSurface.copy(alpha = 0.6f),
        )
    }
}
