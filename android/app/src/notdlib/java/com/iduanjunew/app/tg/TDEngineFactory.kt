package com.iduanjunew.app.tg

import com.iduanjunew.app.core.tg.TDEngine

/** Stub factory used when built with `-Pidj.tdlib=false`. */
object TDEngineFactory {
    val available: Boolean = false
    fun make(): TDEngine? = null
}
