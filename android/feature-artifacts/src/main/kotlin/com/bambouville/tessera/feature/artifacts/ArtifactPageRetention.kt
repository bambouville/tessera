package com.bambouville.tessera.feature.artifacts

/** Process-only admission; showing alone updates recency, newest last. */
internal class ArtifactPageRetention<Page>(private val release: (Page) -> Unit) {
    companion object { const val CAPACITY = 4 }
    private val pages = linkedMapOf<String, Page>()
    var visible: String? = null
        private set
    val ids: List<String> get() = pages.keys.toList()

    fun get(id: String): Page? = pages[id]
    fun put(id: String, page: Page) { pages.put(id, page)?.takeUnless { it === page }?.let(release) }
    fun show(id: String?) {
        visible = id
        if (id != null) pages.remove(id)?.let { pages[id] = it }
        while (pages.size > CAPACITY) remove(pages.keys.first())
    }
    fun hide() { visible = null }
    fun trim() { pages.keys.toList().filter { it != visible }.forEach(::remove) }
    fun remove(id: String) {
        pages.remove(id)?.let(release)
        if (visible == id) visible = null
    }
}

/** Only the first start explicitly armed for a remembered address may restore. */
internal class ArtifactWebRestoreNavigation {
    private var expected: String? = null
    private var address: String? = null
    private var generation = 0L
    private var bound: Long? = null
    fun expect(address: String) { expected = address; bound = null }
    fun started(address: String): Boolean {
        generation++
        this.address = address
        bound = generation.takeIf { expected == address }
        expected = null
        return bound != null
    }
    fun finished(address: String): Long? = bound?.takeIf { this.address == address && it == generation }
    fun current(token: Long): Boolean = bound == token && generation == token
    fun cancel() { generation++; bound = null; expected = null }
}
