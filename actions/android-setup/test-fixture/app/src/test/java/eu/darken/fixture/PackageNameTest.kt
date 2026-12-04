package eu.darken.fixture

import android.app.Application
import android.os.Build
import org.junit.Assert.assertEquals
import org.junit.Test
import org.junit.runner.RunWith
import org.robolectric.RobolectricTestRunner
import org.robolectric.RuntimeEnvironment
import org.robolectric.annotation.Config

@RunWith(RobolectricTestRunner::class)
@Config(sdk = [36], application = Application::class)
class PackageNameTest {

    @Test
    fun `boots SDK 36 with the app package`() {
        assertEquals(36, Build.VERSION.SDK_INT)
        assertEquals("eu.darken.fixture", RuntimeEnvironment.getApplication().packageName)
    }
}
