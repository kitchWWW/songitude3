package com.brianellissound.songitude.data

import android.content.Context
import android.location.Address
import android.location.Geocoder
import android.os.Build
import com.brianellissound.songitude.model.GeoUtils
import com.brianellissound.songitude.model.LatLngD
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.suspendCancellableCoroutine
import kotlinx.coroutines.withContext
import java.text.Normalizer
import java.util.Locale
import java.util.concurrent.ConcurrentHashMap
import kotlin.coroutines.resume

/**
 * The walk list's search box, by words. Ported rule for rule from `WalkSearch` in
 * ios/.../RemoteCatalog.swift: the same query has to find the same walks on either phone.
 */
object WalkSearch {
    private val MARKS = Regex("\\p{Mn}+")
    private val SPACE = Regex("\\s+")

    /** Case- and accent-insensitive, so "cafe" finds "Café" (iOS folds the same way). */
    fun fold(s: String): String =
        Normalizer.normalize(s, Normalizer.Form.NFD).replace(MARKS, "").lowercase(Locale.ROOT)

    /**
     * Every word of the query has to begin a word somewhere in the walk: its name, creator, artist
     * name or description. A walk whose name holds every word comes first, then one found through
     * its artist, then through its description, each group in the list's own nearest-first order.
     *
     * In a description a word of one or two letters has to be the whole word. Names are typed
     * ahead ("la" → Lament), but prose starts a word with almost any two letters: "LA" found three
     * walks through "landscape" and "late". "DC" and "NYC" still find the walks that say so.
     */
    fun textMatches(
        query: String,
        walks: List<RemoteWalk>,
        artistName: (RemoteWalk) -> String?,
    ): List<RemoteWalk> {
        val words = fold(query).split(SPACE).filter { it.isNotEmpty() }
        if (words.isEmpty()) return emptyList()
        return walks.withIndex().mapNotNull { (i, w) ->
            val name = fold(w.name)
            val people = fold(w.creatorText + "\n" + (artistName(w) ?: ""))
            val about = fold(w.about ?: "")
            fun inName(q: String) = find(q, name)
            fun inPeople(q: String) = inName(q) || find(q, people)
            fun anywhere(q: String) = inPeople(q) || find(q, about, whole = q.length < 3)
            val rank = when {
                words.all(::inName) -> 0
                words.all(::inPeople) -> 1
                words.all(::anywhere) -> 2
                else -> return@mapNotNull null
            }
            Triple(rank, i, w)
        }.sortedWith(compareBy({ it.first }, { it.second })).map { it.third }
    }

    /** Whether [word] starts a word in [hay] — or, with [whole], is one. Anywhere-in-a-word made two
     *  letters useless: "la" found six of nine walks through "place" and "play". */
    private fun find(word: String, hay: String, whole: Boolean = false): Boolean {
        var i = hay.indexOf(word)
        while (i >= 0) {
            val end = i + word.length
            val startsWord = i == 0 || !hay[i - 1].isLetterOrDigit()
            val endsWord = end == hay.length || !hay[end].isLetterOrDigit()
            if (startsWord && (!whole || endsWord)) return true
            i = hay.indexOf(word, i + 1)
        }
        return false
    }
}

/** A place the search text named, as the system geocoder understood it. */
data class SearchPlace(
    val label: String,
    val scope: Scope,
    val point: LatLngD,
    /** Administrative area, as this geocoder spells it ("Texas"). */
    val region: String?,
    /** ISO code. */
    val country: String?,
) {
    /**
     * How the place is matched against walks. A city has a centre and a size, so walks are found by
     * distance. A state or a country has neither a useful centre nor, on Android, any size at all
     * (`Address` carries no bounds), so those are matched by asking which state and country each
     * walk is in instead. iOS reaches the same rule for its own reasons — see `SearchPlace.Scope`.
     */
    enum class Scope { LOCAL, REGION, COUNTRY }

    /** The search section's heading: "Near New York", "In Texas". */
    val heading: String get() = (if (scope == Scope.LOCAL) "Near " else "In ") + label
}

/**
 * The walk list's search box, by place: "NYC", "Brooklyn", "Texas", a zip code. Ported rule for
 * rule from `PlaceSearch` in ios/.../RemoteCatalog.swift. The geocoder is Google's here and
 * Apple's there, so a name can land a little differently (PARITY.md); the rules are the same.
 *
 * Only the typed text goes to the geocoder, never the listener's location, which stays on the
 * phone as the privacy policy promises. Reverse lookups send a walk's published centre, which is
 * public already.
 */
object PlaceSearch {
    /** How far from a city-sized place a walk can be and still be "near" it: all five boroughs of
     *  New York, the same figure as iOS. */
    const val LOCAL_RADIUS_M = 40_000.0

    private data class Area(val region: String?, val country: String?)

    /** Each walk's state and country, looked up once per process and only when a search names a
     *  state or a country. Keyed by id and centre, so a walk republished somewhere else is redone. */
    private val walkAreas = ConcurrentHashMap<String, Area>()

    /**
     * The place the text names, or null when it names none or only a street. Words that are walk
     * names often resolve to a street somewhere, and a walk shown as "near" a stranger's lane would
     * be nonsense, so street-level answers are dropped.
     */
    suspend fun lookUp(context: Context, query: String): SearchPlace? {
        val a = geocode(context, name = query) ?: return null
        if (!a.hasLatitude() || !a.hasLongitude() || !a.thoroughfare.isNullOrEmpty()) return null
        val scope = when {
            !a.locality.isNullOrEmpty() || !a.subLocality.isNullOrEmpty() || !a.postalCode.isNullOrEmpty() ->
                SearchPlace.Scope.LOCAL
            !a.adminArea.isNullOrEmpty() -> SearchPlace.Scope.REGION
            !a.countryCode.isNullOrEmpty() -> SearchPlace.Scope.COUNTRY
            else -> return null
        }
        val label = listOf(a.featureName, a.locality, a.adminArea, a.countryName)
            .firstOrNull { !it.isNullOrEmpty() } ?: query
        return SearchPlace(label, scope, LatLngD(a.latitude, a.longitude), a.adminArea, a.countryCode)
    }

    /** The walks at [place]: nearest-first around a city, in list order across a state or country. */
    suspend fun walksAt(context: Context, place: SearchPlace, walks: List<RemoteWalk>): List<RemoteWalk> =
        when (place.scope) {
            SearchPlace.Scope.LOCAL -> walks
                .mapNotNull { w -> w.centerCoord?.let { w to GeoUtils.distance(place.point, it) } }
                .filter { it.second <= LOCAL_RADIUS_M }
                .sortedBy { it.second }
                .map { it.first }
            SearchPlace.Scope.REGION, SearchPlace.Scope.COUNTRY -> walks.filter { w ->
                val area = areaOf(context, w) ?: return@filter false
                val sameCountry = area.country != null && area.country == place.country
                if (place.scope == SearchPlace.Scope.COUNTRY) sameCountry
                else sameCountry && area.region == place.region
            }
        }

    private suspend fun areaOf(context: Context, w: RemoteWalk): Area? {
        val c = w.centerCoord ?: return null
        val key = "${w.id}@${c.lat},${c.lng}"
        walkAreas[key]?.let { return it }
        val a = geocode(context, point = c) ?: return null
        return Area(a.adminArea, a.countryCode).also { walkAreas[key] = it }
    }

    /**
     * One geocoder call — forward for [name], reverse for [point] — first answer only. Android 13
     * added a callback form and deprecated the blocking one, which still has to serve 8–12
     * (minSdk 26), on the IO pool. No geocoder (some devices ship without one), no network, or an
     * error all mean "no place".
     */
    private suspend fun geocode(context: Context, name: String? = null, point: LatLngD? = null): Address? {
        if (!Geocoder.isPresent()) return null
        val g = Geocoder(context, Locale.getDefault())
        return if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.TIRAMISU) {
            suspendCancellableCoroutine { cont ->
                val listener = object : Geocoder.GeocodeListener {
                    override fun onGeocode(addresses: MutableList<Address>) {
                        if (cont.isActive) cont.resume(addresses.firstOrNull())
                    }
                    override fun onError(errorMessage: String?) {
                        if (cont.isActive) cont.resume(null)
                    }
                }
                runCatching {
                    if (name != null) g.getFromLocationName(name, 1, listener)
                    else if (point != null) g.getFromLocation(point.lat, point.lng, 1, listener)
                    else cont.resume(null)
                }.onFailure { if (cont.isActive) cont.resume(null) }
            }
        } else withContext(Dispatchers.IO) {
            @Suppress("DEPRECATION")
            runCatching {
                when {
                    name != null -> g.getFromLocationName(name, 1)
                    point != null -> g.getFromLocation(point.lat, point.lng, 1)
                    else -> null
                }?.firstOrNull()
            }.getOrNull()
        }
    }
}
