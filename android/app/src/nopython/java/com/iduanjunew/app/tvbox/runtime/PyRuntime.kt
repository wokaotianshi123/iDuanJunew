package com.iduanjunew.app.tvbox.runtime

import android.content.Context
import com.iduanjunew.app.core.tvbox.PyEngine

/** Build without the embedded Python (`-Pidj.python` not set). */
object PyRuntime {
    const val INCLUDED = false
    @Suppress("UNUSED_PARAMETER") fun create(ctx: Context): PyEngine? = null
}
