package eu.darken.fixture

import javax.inject.Inject

class Greeter @Inject constructor() {
    fun greeting(): String = "Hello from the fixture"
}
