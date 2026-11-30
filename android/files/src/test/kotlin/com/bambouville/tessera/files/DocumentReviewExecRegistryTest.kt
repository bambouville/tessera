package com.bambouville.tessera.files

import kotlinx.coroutines.test.runTest
import org.junit.Assert.*
import org.junit.Test

class DocumentReviewExecRegistryTest {
    @Test fun documentWriteUsesTheHeldRouteWithExactStdinAndRawReceiptBound()=runTest{
        val stdin="eyJ2ZXJzaW9uIjoxfQ==\n".encodeToByteArray();var writes=0
        val handle=ChangesetExecRegistry.register("document-fixture",{true},ChangesetExec{_,_->error("document must not use the no-stdin overload")},
            DocumentReviewExec{shell,limit,input->assertEquals("write plan",shell);assertEquals(4096,limit);assertArrayEquals(stdin,input);writes++;ChangesetExecResult("/tmp/review.json\u0000".encodeToByteArray(),byteArrayOf(),0)})
        try{assertNotNull(ChangesetExecRegistry.document("document-fixture","write plan",stdin));assertEquals(1,writes)}finally{handle.close()}
    }
    @Test fun routeLossRefusesTheReceiptWithoutOpeningAnotherConnection()=runTest{
        var live=true
        val handle=ChangesetExecRegistry.register("document-route-loss",{live},ChangesetExec{_,_->null},
            DocumentReviewExec{_,_,_->live=false;ChangesetExecResult("/tmp/review.json\u0000".encodeToByteArray(),byteArrayOf(),0)})
        try{assertNull(ChangesetExecRegistry.document("document-route-loss","write",byteArrayOf(10)))}finally{handle.close()}
    }
    @Test fun loadAndSnapshotUseSameRouteWithoutStdinAndHonorCoreBounds()=runTest {
        val host="document-reads";var calls=0
        val handle=ChangesetExecRegistry.register(host,{true},ChangesetExec{_,_->error("wrong route")},DocumentReviewExec{_,limit,input->
            assertNull(input);assertTrue(limit in listOf(69664,262149));calls++;ChangesetExecResult(byteArrayOf(),byteArrayOf(),0)
        })
        try {
            assertNotNull(ChangesetExecRegistry.documentRouteKey(host))
            ChangesetExecRegistry.document(host,"load",null,69664)
            ChangesetExecRegistry.document(host,"snapshot",null,262149)
            assertEquals(2,calls)
        } finally {handle.close()}
        assertNull(ChangesetExecRegistry.documentRouteKey(host));assertNull(ChangesetExecRegistry.document(host,"offline",null,69664))
    }
    @Test fun openableFilesNeverDialAndHeldFilesServeBothReadsAndWrites()=runTest {
        var held=false;var opens=0;var commands=0
        val source=object:ArtifactLiveFiles {
            override val hasLiveArtifactChannel get()=held
            override val canOpenArtifactChannel get()=!held
            override val artifactHome:String?=null
            override val artifactDirectory:String?=null
            override suspend fun openArtifactChannel(){opens++;error("review must never open Files")}
            override suspend fun readArtifactOnLiveChannel(path:String,output:java.io.OutputStream,maxBytes:Long):ArtifactRemoteStat?=null
            override suspend fun statArtifactOnLiveChannel(path:String):ArtifactRemoteStat?=null
            override suspend fun probeOnLiveChannel(command:String):String?=error("no probe")
            override suspend fun documentReviewCommand(command:String,maximumBytes:Int,stdin:ByteArray?):ChangesetExecResult {
                commands++
                val bytes=if(maximumBytes==262149) "TDS1\u0000".encodeToByteArray()+ByteArray(262144){120} else byteArrayOf()
                return ChangesetExecResult(bytes,byteArrayOf(),0)
            }
        }
        val handle=ArtifactLiveFilesRegistry.register("review-held-files","fixture",source,{true},{true})
        try {
            assertNull(ChangesetExecRegistry.document("review-held-files","load",null,69664))
            assertEquals(0,opens);assertEquals(0,commands)
            held=true
            assertNotNull(ChangesetExecRegistry.document("review-held-files","load",null,69664))
            assertNotNull(ChangesetExecRegistry.document("review-held-files","write",byteArrayOf(10)))
            val snapshot=requireNotNull(ChangesetExecRegistry.document("review-held-files","snapshot",null,262149))
            assertEquals(262149,snapshot.stdout.size);assertFalse(snapshot.capped)
            assertEquals(3,commands);assertEquals(0,opens)
        } finally {handle.close()}
    }
}
