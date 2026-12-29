package nl.denoronha.deckhand.vivocube

import android.app.Activity
import android.graphics.Color
import android.graphics.Typeface
import android.os.Bundle
import android.view.Gravity
import android.widget.LinearLayout
import android.widget.TextView
import kotlin.concurrent.thread

class HomeAssistantSetupActivity : Activity() {
    override fun onCreate(savedInstanceState: Bundle?) {
        super.onCreate(savedInstanceState)
        val content = LinearLayout(this).apply {
            orientation = LinearLayout.VERTICAL
            gravity = Gravity.CENTER
            setBackgroundColor(Color.rgb(18, 20, 24))
        }
        val title = TextView(this).apply {
            text = "Verify Home Assistant"
            textSize = 20f
            setTextColor(Color.WHITE)
            gravity = Gravity.CENTER
        }
        val code = TextView(this).apply {
            text = "Loading verification code…"
            textSize = 26f
            typeface = Typeface.MONOSPACE
            setTextColor(Color.WHITE)
            gravity = Gravity.CENTER
        }
        val caption = TextView(this).apply {
            text = "Enter this code in Deckhand to save your Home Assistant settings."
            textSize = 14f
            setTextColor(Color.LTGRAY)
            gravity = Gravity.CENTER
        }
        content.addView(title)
        content.addView(code)
        content.addView(caption)
        setContentView(content)
        thread(name = "Home Assistant verification") {
            val result = runCatching { HomeAssistantCubeProvisioning.setupCode(applicationContext) }
            runOnUiThread {
                if (!isFinishing && !isDestroyed) {
                    code.text = result.getOrDefault("Verification code unavailable")
                    if (result.isFailure) caption.text = "Close this screen and try again."
                }
            }
        }
    }
}
