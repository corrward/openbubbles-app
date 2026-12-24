package com.bluebubbles.messaging.services.sms

import android.app.Activity
import android.app.NotificationManager
import android.content.BroadcastReceiver
import android.content.ContentUris
import android.content.Context
import android.content.Intent
import android.net.Uri
import android.provider.ContactsContract
import android.provider.Telephony
import android.util.Log
import com.google.android.mms.pdu_alt.PduParser
import com.google.android.mms.pdu_alt.PduPersister
import com.google.android.mms.pdu_alt.RetrieveConf
import java.io.File

class MmsDownloadReceiver : BroadcastReceiver() {
    override fun onReceive(context: Context, intent: Intent) {
        if (intent.action != ACTION_MMS_DOWNLOADED) return
        val filePath = intent.getStringExtra(EXTRA_FILE_PATH) ?: return
        val stubId = intent.getLongExtra(EXTRA_STUB_ID, -1L)
        val subscription = intent.getIntExtra(EXTRA_SUB_ID, -1)
        val file = File(filePath)

        if (resultCode != Activity.RESULT_OK) {
            Log.e(TAG, "MMS download failed with resultCode=$resultCode for stubId=$stubId")
            file.delete()
            return
        }

        receiveCarrierDelivery(context, "Persist downloaded MMS") delivery@{ app ->
            try {
                if (!file.exists()) return@delivery
                val bytes = file.readBytes()
                val pdu = PduParser(bytes).parse()
                if (pdu is RetrieveConf) {
                    val uri = PduPersister.getPduPersister(app).persist(
                        pdu,
                        Telephony.Mms.Inbox.CONTENT_URI,
                        true,
                        true,
                        null,
                        subscription,
                    )
                    if (uri != null) {
                        Log.i(TAG, "Downloaded MMS persisted at $uri (stubId=$stubId)")
                        if (stubId >= 0) {
                            app.contentResolver.delete(
                                ContentUris.withAppendedId(Telephony.Mms.Inbox.CONTENT_URI, stubId),
                                null,
                                null,
                            )
                            app.getSystemService(NotificationManager::class.java)
                                ?.cancel("local-mms", stubId.toInt())
                        }
                        try {
                            val mmsId = ContentUris.parseId(uri)
                            val rawSender = pdu.from?.string?.takeIf { it.isNotBlank() && it != "insert-address-token" }
                            val displaySender = rawSender?.let { addr ->
                                try {
                                    val lookupUri = Uri.withAppendedPath(ContactsContract.PhoneLookup.CONTENT_FILTER_URI, Uri.encode(addr))
                                    app.contentResolver.query(lookupUri, arrayOf(ContactsContract.PhoneLookup.DISPLAY_NAME), null, null, null)?.use { c ->
                                        if (c.moveToFirst()) c.getString(0)?.takeIf { it.isNotBlank() } else null
                                    } ?: addr
                                } catch (_: Exception) { addr }
                            }
                            var textBody: String? = null
                            var hasImage = false
                            var hasAttachment = false
                            val pduBody = pdu.body
                            if (pduBody != null) {
                                for (i in 0 until pduBody.partsNum) {
                                    val part = pduBody.getPart(i)
                                    val ct = part.contentType?.let { String(it, Charsets.UTF_8) } ?: ""
                                    if (ct.startsWith("text/plain")) {
                                        val txt = part.data?.let { String(it, Charsets.UTF_8).trim() }
                                        if (!txt.isNullOrEmpty()) textBody = if (textBody == null) txt else "$textBody\n$txt"
                                    } else if (ct.startsWith("image/")) {
                                        hasImage = true
                                        hasAttachment = true
                                    } else if (!ct.startsWith("application/smil") && !ct.startsWith("text/")) {
                                        hasAttachment = true
                                    }
                                }
                            }
                            val displayBody = textBody ?: if (hasImage) "Photo" else if (hasAttachment) "Attachment" else "New MMS message"
                            CarrierNotifications.incomingMms(app, mmsId, displaySender, displayBody)
                        } catch (e: Exception) {
                            Log.w(TAG, "Downloaded MMS persisted but notification failed: ${e.message}")
                        }
                    }
                } else {
                    Log.w(TAG, "Downloaded PDU was not RetrieveConf: ${pdu?.javaClass?.simpleName}")
                }
            } finally {
                file.delete()
            }
        }
    }

    companion object {
        const val ACTION_MMS_DOWNLOADED = "com.bluebubbles.messaging.MMS_DOWNLOADED"
        const val EXTRA_FILE_PATH = "file_path"
        const val EXTRA_STUB_ID = "stub_id"
        const val EXTRA_SUB_ID = "sub_id"
        private const val TAG = "MmsDownloadReceiver"
    }
}

