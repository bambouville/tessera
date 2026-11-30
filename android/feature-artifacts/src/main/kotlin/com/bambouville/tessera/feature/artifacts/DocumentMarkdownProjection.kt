package com.bambouville.tessera.feature.artifacts

import com.bambouville.tessera.core.bridge.*
import java.io.File
import java.util.Base64

internal data class DocumentMarkdownProjection(val bytes: ByteArray, val html: String, val blocks: List<DocumentRenderedBlock>,
    val elementSources: Map<String, Pair<DocumentSourceRange, List<String>>>, val elements:List<DocumentMarkedElement>,
    val linkDestinations: List<String> = emptyList()) {
    fun linkDestination(url: String, base: String): String? {
        val prefix = base + "link/"
        if (!url.startsWith(prefix)) return null
        return url.removePrefix(prefix).toIntOrNull()?.let(linkDestinations::getOrNull)
    }
}
/** One complete parse owns original source coordinates, including nested containers and references. */
internal fun documentHtmlEscape(value: String) = value.replace("&","&amp;").replace("<","&lt;").replace(">","&gt;").replace("\"","&quot;").replace("'","&#39;")

/** Base64 characters of embedded images one page may hold (about 12 MiB of images). */
internal const val DOCUMENT_IMAGE_PAGE_BUDGET = 16L * 1024 * 1024

internal fun documentMarkdownProjection(bytes: ByteArray, stagedImages: Map<String, File> = emptyMap(),
    imageBudget: Long = DOCUMENT_IMAGE_PAGE_BUDGET): DocumentMarkdownProjection {
    require(bytes.size <= 128*1024) // the existing shared Markdown parser's complete-input ceiling
    val source=bytes.decodeToString(throwOnInvalidSequence=true)
    val tree = requireNotNull(SharedAgentMarkdown.parseDocument(source))
    require(!tree.truncated)
    val blocks=mutableListOf<DocumentRenderedBlock>(); val elementSources=mutableMapOf<String,Pair<DocumentSourceRange,List<String>>>()
    val headings=mutableListOf<String>()
    val links=mutableListOf<String>()
    val elements=mutableListOf<DocumentMarkedElement>()
    var currentRange=DocumentSourceRange(1,1)
    // Each staged file is read and encoded once. The page as a whole is
    // bounded: an image repeated in every row must not multiply into
    // hundreds of MiB of page text. Past the bound an image shows its alt.
    val encodedImages=HashMap<File,String>(); var imageRoom=imageBudget
    fun elementRecord(tag:String,excerpt:String?,alt:String?=null,src:String?=null):String {
        val signature=listOf(tag,excerpt.orEmpty(),alt.orEmpty(),src.orEmpty()).joinToString("\u0000").encodeToByteArray()
        val digest=java.security.MessageDigest.getInstance("SHA-256").digest(signature).take(12).joinToString(""){"%02x".format(it)}
        val id="review-element-${elements.size}-$digest";val locator="$tag#$id"
        elementSources[locator]=currentRange to headings.toList()
        elements+=DocumentMarkedElement(locator,tag,alt=alt?.let { boundedDocumentText(it,2048) },src=src?.takeIf { it.encodeToByteArray().size<=4096 },excerpt=excerpt?.let { boundedDocumentText(it,2048) },source=currentRange,headingPath=headings.toList())
        return id
    }
    fun text(nodes: List<SharedAgentMarkdownNode>): String = nodes.joinToString("") { n -> when(n.kind) {
        "image" -> ""; "softBreak" -> " "; "lineBreak" -> "\n"; else -> n.text ?: text(n.children)
    } }
    fun inline(nodes: List<SharedAgentMarkdownNode>): String = nodes.joinToString("") { n ->
        val body=if(n.children.isNotEmpty()) inline(n.children) else documentHtmlEscape(n.text.orEmpty())
        when(n.kind) {
            "strong" -> "<strong>$body</strong>"; "emphasis" -> "<em>$body</em>"; "strikethrough" -> "<s>$body</s>"
            "inlineCode" -> "<code>$body</code>"; "softBreak" -> " "; "lineBreak" -> "\n"
            "link" -> {
                val index = links.size
                links += n.destination.orEmpty()
                "<a href=\"link/$index\">$body</a>"
            }
            "image" -> {
                val image=stagedImages[n.destination]
                val data=image?.takeIf { it.length()<=262144 }
                    ?.let { file -> encodedImages.getOrPut(file) { Base64.getEncoder().encodeToString(file.readBytes()) } }
                    ?.takeIf { it.length<=imageRoom }
                if(data!=null) imageRoom-=data.length
                "<img id=\"${elementRecord("img",null,text(n.children),n.destination)}\" alt=\"${documentHtmlEscape(text(n.children))}\" src=\"${if(data!=null) "data:image/${image?.extension};base64,$data" else ""}\">"
            }
            else -> body
        }
    }
    val html=StringBuilder()
    fun render(node: SharedAgentMarkdownNode, parent: DocumentSourceRange = DocumentSourceRange(1,source.count { it=='\n' }+1L)): String {
            val sourceStart = node.sourceStartLine
            val sourceEnd = node.sourceEndLine
            val range = if(sourceStart != null && sourceEnd != null)
                DocumentSourceRange(sourceStart.toLong(),sourceEnd.toLong()) else parent
            currentRange = range
            if(node.kind=="heading") {
                val level=(node.level?:1).coerceIn(1,6)
                while(headings.size>=level)headings.removeAt(headings.lastIndex)
                while(headings.size<level-1)headings.add("")
                headings.add(text(node.children))
            }
            fun element(tag: String, body: String): String {
                val id=elementRecord(tag,if(node.kind=="codeBlock")node.text else text(node.children))
                return "<$tag id=\"$id\">$body</$tag>"
            }
            fun leaf(tag: String, body: String, plain: String): String {
                if(plain.isEmpty())return "<$tag>$body</$tag>"
                val id="b${blocks.size}"; blocks+=DocumentRenderedBlock(id,ChangesetBytes(plain),range,headings.toList())
                return "<$tag data-review-block=\"$id\">$body</$tag>"
            }
            return when(node.kind) {
                "paragraph" -> leaf("p",inline(node.children),text(node.children))
                "heading" -> leaf("h${node.level?:1}",inline(node.children),text(node.children))
                "codeBlock" -> {
                    val label=node.language?.takeIf { it.isNotBlank() }?.let { "<div data-tessera-review-overlay class=\"code-language\">${documentHtmlEscape(it)}</div>" }.orEmpty()
                    element("pre",label+leaf("code",documentHtmlEscape(node.text.orEmpty()),node.text.orEmpty()))
                }
                "table" -> {
                    val id = elementRecord("table", null)
                    "<div class=\"table-scroll\"><table id=\"$id\">${node.children.joinToString(""){render(it,range)}}</table></div>"
                }
                "tableRow" -> "<tr>${node.children.joinToString(""){render(it,range)}}</tr>"
                "tableCell" -> {
                    val tag=if(node.level==1)"th" else "td"
                    val cell=leaf(tag,inline(node.children),text(node.children))
                    val alignment=node.alignment?.takeIf { it in setOf("left","center","right") } ?: "left"
                    cell.replaceFirst("<$tag", "<$tag style=\"text-align:$alignment\"")
                }
                "unorderedList" -> "<ul>${node.children.joinToString(""){render(it,range)}}</ul>"
                "orderedList" -> "<ol start=\"${node.start?:1}\">${node.children.joinToString(""){render(it,range)}}</ol>"
                "listItem" -> "<li${node.checked?.let{if(it)" style=\"list-style-type:'☑ '\""else" style=\"list-style-type:'☐ '\""}.orEmpty()}>${node.children.joinToString(""){render(it,range)}}</li>"
                "quote" -> "<blockquote>${node.children.joinToString(""){render(it,range)}}</blockquote>"
                "thematicBreak" -> "<hr>"
                "text" -> "<p data-tessera-review-overlay>${documentHtmlEscape(node.text.orEmpty())}</p>"
                else -> leaf("p",inline(node.children),text(node.children))
            }
    }
    tree.blocks.forEach { html.append(render(it)) }
    require(blocks.size<=1024 && blocks.sumOf { it.text.bytes.size }<=262144)
    return DocumentMarkdownProjection(bytes,html.toString(),blocks,elementSources,elements,links)
}

/** Truncate optional observations on Unicode scalar boundaries, never split UTF-8. */
internal fun boundedDocumentText(text: String, maximum: Int): String {
    val bytes = text.encodeToByteArray()
    if (bytes.size <= maximum) return text
    var end = maximum
    while(end > 0 && (bytes[end].toInt() and 0xc0) == 0x80) end--
    return bytes.copyOf(end).decodeToString()
}
