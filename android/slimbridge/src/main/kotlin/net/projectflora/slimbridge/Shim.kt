//
// The injectable JS shim, packaged as an asset of the library.
//

package net.projectflora.slimbridge

import android.content.Context

/** Reads the shim that js/ generates into the library's assets (android/README.md, "JS shim"). */
internal object Shim {
    /** The asset path: the Android entry of `SHIM_COPIES` in js/scripts/shim-build.ts. */
    private const val ASSET_PATH = "slimbridge/slimbridge.js"

    @Volatile private var source: String? = null

    fun load(context: Context): String =
        source ?: context.assets.open(ASSET_PATH).bufferedReader(Charsets.UTF_8).use { it.readText() }.also { source = it }
}
