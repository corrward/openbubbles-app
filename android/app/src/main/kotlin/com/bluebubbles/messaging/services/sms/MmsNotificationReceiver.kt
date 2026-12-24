package com.bluebubbles.messaging.services.sms

import android.app.PendingIntent
import android.content.BroadcastReceiver
import android.content.ContentUris
import android.content.Context
import android.content.Intent
import android.provider.Telephony
import android.telephony.SmsManager
import android.util.Log
import androidx.core.content.FileProvider
import com.bluebubbles.messaging.R
import com.google.android.mms.pdu_alt.NotificationInd
import com.google.android.mms.pdu_alt.PduParser
import com.google.android.mms.pdu_alt.PduPersister
import java.io.File

class MmsNotificationReceiver : BroadcastReceiver() {
    @Suppress("DEPRECATION")
    override fun onReceive(context: Context, intent: Intent) {
        if (intent.action != Telephony.Sms.Intents.WAP_PUSH_DELIVER_ACTION ||
            intent.type != "application/vnd.wap.mms-message") return
        receiveCarrierDelivery(context, "Incoming MMS notification") delivery@ { app ->
            val bytes = intent.getByteArrayExtra("data") ?: return@delivery
            val notification = PduParser(bytes).parse() as? NotificationInd ?: return@delivery
            val location = notification.contentLocation ?: return@delivery
            if (location.isEmpty()) return@delivery
            val subscription = intent.subscriptionId()
            val transactionId = notification.transactionId
            val manager = if (subscription >= 0) {
                SmsManager.getSmsManagerForSubscriptionId(subscription)
            } else {
                SmsManager.getDefault()
            }
            if (location.last() == '='.code.toByte() && transactionId != null && transactionId.isNotEmpty()) {
                if (manager.carrierConfigValues?.getBoolean(SmsManager.MMS_CONFIG_APPEND_TRANSACTION_ID) == true) {
                    notification.contentLocation = location + transactionId
                }
            }

            val locationUrl = notification.contentLocation.toString(Charsets.ISO_8859_1)
            val selection = if (subscription >= 0) "ct_l=? AND m_type=? AND sub_id=?" else "ct_l=? AND m_type=?"
            val args = mutableListOf(locationUrl, notification.messageType.toString())
            if (subscription >= 0) args.add(subscription.toString())
            val existingId = app.contentResolver.query(
                Telephony.Mms.Inbox.CONTENT_URI, arrayOf("_id"), selection, args.toTypedArray(), null,
            )?.use { if (it.moveToFirst()) it.getLong(0) else null }

            val stubId = existingId ?: run {
                val uri = PduPersister.getPduPersister(app).persist(
                    notification, Telephony.Mms.Inbox.CONTENT_URI, true, false, null, subscription,
                ) ?: return@delivery
                ContentUris.parseId(uri)
            }

            CarrierNotifications.pendingMms(app, stubId)

            val mmsDir = File(app.cacheDir, "mms").apply { mkdirs() }
            val tempFile = File(mmsDir, "recv_${stubId}_${System.currentTimeMillis()}.pdu").apply { createNewFile() }
            val contentUri = FileProvider.getUriForFile(
                app,
                app.getString(R.string.file_provider),
                tempFile,
            )
            val downloadedIntent = Intent(app, MmsDownloadReceiver::class.java).apply {
                action = MmsDownloadReceiver.ACTION_MMS_DOWNLOADED
                putExtra(MmsDownloadReceiver.EXTRA_FILE_PATH, tempFile.absolutePath)
                putExtra(MmsDownloadReceiver.EXTRA_STUB_ID, stubId)
                putExtra(MmsDownloadReceiver.EXTRA_SUB_ID, subscription)
            }
            val pendingIntent = PendingIntent.getBroadcast(
                app,
                stubId.toInt(),
                downloadedIntent,
                PendingIntent.FLAG_UPDATE_CURRENT or PendingIntent.FLAG_MUTABLE,
            )
            Log.i("MmsNotificationReceiver", "Downloading MMS stubId=$stubId from $locationUrl")
            manager.downloadMultimediaMessage(app, locationUrl, contentUri, null, pendingIntent)
        }
    }
}