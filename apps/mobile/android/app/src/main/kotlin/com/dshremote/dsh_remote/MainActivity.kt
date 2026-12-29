package com.dshremote.dsh_remote

import android.content.Intent
import android.app.NotificationChannel
import android.app.NotificationManager
import android.app.PendingIntent
import android.os.Build
import android.content.pm.PackageManager
import androidx.core.app.NotificationCompat
import androidx.core.app.NotificationManagerCompat
import android.os.Bundle
import android.util.Base64
import android.view.WindowManager
import io.flutter.embedding.android.FlutterFragmentActivity
import io.flutter.embedding.engine.FlutterEngine
import io.flutter.plugin.common.MethodChannel
import java.math.BigInteger
import java.nio.charset.StandardCharsets
import java.security.AlgorithmParameters
import java.security.KeyFactory
import java.security.KeyPairGenerator
import java.security.spec.ECGenParameterSpec
import java.security.spec.ECParameterSpec
import java.security.spec.ECPoint
import java.security.spec.ECPrivateKeySpec
import java.security.spec.ECPublicKeySpec
import javax.crypto.Cipher
import javax.crypto.KeyAgreement
import javax.crypto.Mac
import javax.crypto.spec.GCMParameterSpec
import javax.crypto.spec.SecretKeySpec

class MainActivity : FlutterFragmentActivity() {
    private lateinit var links: MethodChannel
    private lateinit var alerts: MethodChannel
    private var permissionResult: MethodChannel.Result? = null
    private var visible = false
    private val alertChannel = "dsh_session_events"
    override fun onStart() { super.onStart(); visible = true }
    override fun onStop() { visible = false; super.onStop() }

    private fun enabled(): Boolean {
        val manager = getSystemService(NotificationManager::class.java)
        if (Build.VERSION.SDK_INT >= 26) {
            manager.createNotificationChannel(NotificationChannel(alertChannel, "会话提醒", NotificationManager.IMPORTANCE_DEFAULT))
            if (manager.getNotificationChannel(alertChannel)?.importance == NotificationManager.IMPORTANCE_NONE) return false
        }
        return NotificationManagerCompat.from(this).areNotificationsEnabled()
    }

    override fun onRequestPermissionsResult(requestCode: Int, permissions: Array<out String>, grantResults: IntArray) {
        super.onRequestPermissionsResult(requestCode, permissions, grantResults)
        if (requestCode == 7823) {
            permissionResult?.success(enabled())
            permissionResult = null
        }
    }

    private fun showAlert(data: Map<String, String>): Boolean {
        val kind = data["kind"]
        if ((visible && kind != "test") || !enabled()) return false
        val id = if (kind == "test") 7824 else 7825
        val receipt = java.util.UUID.randomUUID().toString()
        val open = Intent(this, MainActivity::class.java).apply {
            flags = Intent.FLAG_ACTIVITY_CLEAR_TOP or Intent.FLAG_ACTIVITY_SINGLE_TOP
            putExtra("dshAlert", id)
            putExtra("receipt", receipt)
        }
        // Only locally posted targets can be opened. Never trust a session ID from an external intent.
        if (kind != "test") getSharedPreferences("alerts", MODE_PRIVATE).edit()
            .putString("receipt", receipt)
            .putString(id.toString(), org.json.JSONObject(data).toString()).apply()
        val tap = PendingIntent.getActivity(this, id, open, PendingIntent.FLAG_UPDATE_CURRENT or PendingIntent.FLAG_IMMUTABLE)
        val body = when (kind) {
            "approval" -> "有操作等待你确认"
            "test" -> "本机通知测试成功，无需 Google 服务"
            "goal" -> "会话目标已完成"
            else -> "本轮任务已结束，点击查看结果"
        }
        val notification = NotificationCompat.Builder(this, alertChannel)
            .setSmallIcon(R.drawable.ic_session_alert).setContentTitle("DSH Remote")
            .setContentText(body).setVisibility(NotificationCompat.VISIBILITY_PRIVATE)
            .setContentIntent(tap).setAutoCancel(true).build()
        getSystemService(NotificationManager::class.java).notify(id, notification)
        return true
    }

    private fun consumeAlert(intent: Intent?): Map<String, String>? {
        val id = intent?.getIntExtra("dshAlert", 0) ?: return null
        if (id != 7825) return null
        intent.removeExtra("dshAlert")
        val prefs = getSharedPreferences("alerts", MODE_PRIVATE)
        val receipt = prefs.getString("receipt", null) ?: return null
        if (receipt != intent.getStringExtra("receipt")) return null
        val item = org.json.JSONObject(prefs.getString("7825", null) ?: return null)
        prefs.edit().clear().apply()
        return item.keys().asSequence().associateWith { item.optString(it) }
    }

    override fun onCreate(savedInstanceState: Bundle?) {
        // 远程会话、源码和审批不得出现在系统最近任务缩略图或截屏中。
        window.addFlags(WindowManager.LayoutParams.FLAG_SECURE)
        super.onCreate(savedInstanceState)
    }

    override fun configureFlutterEngine(flutterEngine: FlutterEngine) {
        super.configureFlutterEngine(flutterEngine)
        alerts = MethodChannel(flutterEngine.dartExecutor.binaryMessenger, "com.dshremote/push")
        alerts.setMethodCallHandler { call, result ->
            try {
                when(call.method) {
                    "initialNotification" -> result.success(consumeAlert(intent))
                    "enabled" -> result.success(enabled())
                    "permission" -> {
                        if (Build.VERSION.SDK_INT >= 33 && checkSelfPermission(android.Manifest.permission.POST_NOTIFICATIONS) != PackageManager.PERMISSION_GRANTED && permissionResult == null) {
                            permissionResult = result
                            requestPermissions(arrayOf(android.Manifest.permission.POST_NOTIFICATIONS), 7823)
                        } else result.success(enabled())
                    }
                    "notify" -> result.success(showAlert(call.arguments as Map<String, String>))
                    "settings" -> {
                        startActivity(Intent(android.provider.Settings.ACTION_APPLICATION_DETAILS_SETTINGS, android.net.Uri.parse("package:$packageName")))
                        result.success(null)
                    }
                    else -> result.notImplemented()
                }
            } catch (_: Exception) { result.error("notification", "通知操作失败", null) }
        }
        links = MethodChannel(flutterEngine.dartExecutor.binaryMessenger, "com.dshremote/links")
        links.setMethodCallHandler { call, result ->
            if (call.method == "initialLink") {
                result.success(intent?.dataString)
                intent?.data = null
            } else {
                result.notImplemented()
            }
        }
        MethodChannel(flutterEngine.dartExecutor.binaryMessenger, "com.dshremote/e2ee")
            .setMethodCallHandler { call, result ->
                try {
                    when (call.method) {
                        "generateKeyPair" -> result.success(generateKeyPair())
                        "deriveSessionKey" -> result.success(deriveSessionKey(
                            call.argument<String>("privateKey") ?: "",
                            call.argument<String>("peerPublicKey") ?: "",
                            call.argument<String>("context") ?: ""
                        ))
                        "seal" -> result.success(seal(
                            call.argument<String>("key") ?: "",
                            call.argument<String>("context") ?: "",
                            (call.argument<Number>("sequence") ?: 0).toLong(),
                            call.argument<String>("plaintext") ?: "{}"
                        ))
                        "open" -> result.success(open(
                            call.argument<String>("key") ?: "",
                            call.argument<String>("context") ?: "",
                            call.argument<Map<String, Any>>("envelope") ?: emptyMap()
                        ))
                        else -> result.notImplemented()
                    }
                } catch (error: Throwable) {
                    result.error("e2ee-failed", error.message ?: "E2EE operation failed", null)
                }
            }
    }

    override fun onNewIntent(intent: Intent) {
        super.onNewIntent(intent)
        setIntent(intent)
        consumeAlert(intent)?.let { alerts.invokeMethod("opened", it) }
        intent.dataString?.let { links.invokeMethod("link", it) }
    }

    private val curveSpec: ECParameterSpec by lazy {
        AlgorithmParameters.getInstance("EC").apply {
            init(ECGenParameterSpec("secp256r1"))
        }.getParameterSpec(ECParameterSpec::class.java)
    }

    private fun generateKeyPair(): Map<String, String> {
        val generator = KeyPairGenerator.getInstance("EC")
        generator.initialize(ECGenParameterSpec("secp256r1"))
        val pair = generator.generateKeyPair()
        val privateScalar = (pair.private as java.security.interfaces.ECPrivateKey).s
        val point = (pair.public as java.security.interfaces.ECPublicKey).w
        val publicBytes = byteArrayOf(4) + fixed32(point.affineX) + fixed32(point.affineY)
        return mapOf("privateKey" to encode(fixed32(privateScalar)), "publicKey" to encode(publicBytes))
    }

    private fun deriveSessionKey(privateKey: String, peerPublicKey: String, context: String): String {
        val privateSpec = ECPrivateKeySpec(BigInteger(1, decode(privateKey)), curveSpec)
        val peer = decode(peerPublicKey)
        require(peer.size == 65 && peer[0].toInt() == 4) { "Invalid P-256 public key" }
        val point = ECPoint(BigInteger(1, peer.copyOfRange(1, 33)), BigInteger(1, peer.copyOfRange(33, 65)))
        val factory = KeyFactory.getInstance("EC")
        val agreement = KeyAgreement.getInstance("ECDH")
        agreement.init(factory.generatePrivate(privateSpec))
        agreement.doPhase(factory.generatePublic(ECPublicKeySpec(point, curveSpec)), true)
        return encode(hkdf(agreement.generateSecret(), context.toByteArray(StandardCharsets.UTF_8)))
    }

    private fun seal(key: String, context: String, sequence: Long, plaintext: String): Map<String, Any> {
        require(sequence > 0) { "Invalid sequence" }
        val nonce = ByteArray(12).also { java.security.SecureRandom().nextBytes(it) }
        val cipher = Cipher.getInstance("AES/GCM/NoPadding")
        cipher.init(Cipher.ENCRYPT_MODE, SecretKeySpec(decode(key), "AES"), GCMParameterSpec(128, nonce))
        cipher.updateAAD("$context:$sequence".toByteArray(StandardCharsets.UTF_8))
        val sealed = cipher.doFinal(plaintext.toByteArray(StandardCharsets.UTF_8))
        val tagStart = sealed.size - 16
        return mapOf("version" to 1, "sequence" to sequence, "nonce" to encode(nonce),
            "ciphertext" to encode(sealed.copyOfRange(0, tagStart)), "tag" to encode(sealed.copyOfRange(tagStart, sealed.size)))
    }

    private fun open(key: String, context: String, envelope: Map<String, Any>): String {
        require((envelope["version"] as? Number)?.toInt() == 1) { "Unsupported E2EE version" }
        val sequence = (envelope["sequence"] as? Number)?.toLong() ?: 0
        require(sequence > 0) { "Invalid sequence" }
        val cipher = Cipher.getInstance("AES/GCM/NoPadding")
        cipher.init(Cipher.DECRYPT_MODE, SecretKeySpec(decode(key), "AES"),
            GCMParameterSpec(128, decode(envelope["nonce"] as? String ?: "")))
        cipher.updateAAD("$context:$sequence".toByteArray(StandardCharsets.UTF_8))
        val sealed = decode(envelope["ciphertext"] as? String ?: "") + decode(envelope["tag"] as? String ?: "")
        return String(cipher.doFinal(sealed), StandardCharsets.UTF_8)
    }

    private fun hkdf(secret: ByteArray, info: ByteArray): ByteArray {
        val extract = Mac.getInstance("HmacSHA256")
        extract.init(SecretKeySpec(ByteArray(32), "HmacSHA256"))
        val prk = extract.doFinal(secret)
        val expand = Mac.getInstance("HmacSHA256")
        expand.init(SecretKeySpec(prk, "HmacSHA256"))
        return expand.doFinal(info + byteArrayOf(1)).copyOf(32)
    }

    private fun fixed32(value: BigInteger): ByteArray {
        val raw = value.toByteArray()
        return if (raw.size >= 32) raw.copyOfRange(raw.size - 32, raw.size) else ByteArray(32 - raw.size) + raw
    }

    private fun encode(value: ByteArray): String = Base64.encodeToString(value, Base64.URL_SAFE or Base64.NO_WRAP or Base64.NO_PADDING)
    private fun decode(value: String): ByteArray = Base64.decode(value, Base64.URL_SAFE or Base64.NO_WRAP or Base64.NO_PADDING)
}
