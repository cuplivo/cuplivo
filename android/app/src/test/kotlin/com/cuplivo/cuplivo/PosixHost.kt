package com.cuplivo.cuplivo

import java.io.File
import org.junit.Assume.assumeTrue

/**
 * Skips a case whose *fixture* is the Android filesystem rather than the code
 * under test: absolute `/…` host paths, symlinks, POSIX modes and `/bin/sh`
 * exist on every Android runtime and on CI's ubuntu runner, not on a Windows JVM.
 *
 * Called at the head of the case, so ubuntu still runs it unchanged.
 */
object PosixHost {
    private val posixPaths = File.separatorChar == '/'

    /** Symlinks, `r-x` modes and `/storage/My Notes` as an absolute host path. */
    fun assumeFileSystem() {
        assumeTrue("requires a POSIX filesystem", posixPaths)
    }

    /** Cases that execute `/bin/sh` on the test host itself. */
    fun assumeShell() {
        assumeTrue("requires an executable /bin/sh", posixPaths && File("/bin/sh").canExecute())
    }
}
