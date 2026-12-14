package com.opentune.ui.settings

import androidx.compose.foundation.layout.Arrangement
import androidx.compose.foundation.layout.Column
import androidx.compose.foundation.layout.Row
import androidx.compose.foundation.layout.fillMaxWidth
import androidx.compose.foundation.rememberScrollState
import androidx.compose.foundation.verticalScroll
import androidx.compose.material3.AlertDialog
import androidx.compose.material3.Button
import androidx.compose.material3.MaterialTheme
import androidx.compose.material3.OutlinedButton
import androidx.compose.material3.OutlinedTextField
import androidx.compose.material3.TextButton
import androidx.compose.runtime.Composable
import androidx.compose.runtime.collectAsState
import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.remember
import androidx.compose.runtime.rememberCoroutineScope
import androidx.compose.runtime.setValue
import androidx.compose.ui.Modifier
import androidx.compose.ui.text.input.PasswordVisualTransformation
import androidx.compose.ui.unit.dp
import com.opentune.data.library.CloudSync
import com.opentune.ui.theme.Text
import kotlinx.coroutines.launch

@Composable
internal fun CloudSyncDialog(onDismiss: () -> Unit) {
    val state by CloudSync.state.collectAsState()
    val scope = rememberCoroutineScope()
    // The saved server is never put in a text field: the fields only ever hold a new override.
    var url by remember { mutableStateOf("") }
    var anonKey by remember { mutableStateOf("") }
    var advanced by remember { mutableStateOf(false) }
    var displayName by remember { mutableStateOf("") }
    var email by remember { mutableStateOf("") }
    var password by remember { mutableStateOf("") }
    var busy by remember { mutableStateOf(false) }
    var statusNote by remember { mutableStateOf<String?>(null) }
    var otp by remember { mutableStateOf("") }
    var resendAt by remember { mutableStateOf(0L) }
    var now by remember { mutableStateOf(System.currentTimeMillis()) }
    if (state.needsOtp) {
        androidx.compose.runtime.LaunchedEffect(Unit) {
            while (true) {
                now = System.currentTimeMillis()
                kotlinx.coroutines.delay(1_000)
            }
        }
    }
    val resendIn = ((resendAt - now) / 1_000).coerceAtLeast(0)

    AlertDialog(
        onDismissRequest = onDismiss,
        title = { Text("OpenMusic Account") },
        text = {
            Column(
                modifier = Modifier
                    .fillMaxWidth()
                    .verticalScroll(rememberScrollState()),
                verticalArrangement = Arrangement.spacedBy(10.dp),
            ) {
                Text(
                    when {
                        state.signedIn && state.realtimeConnected -> "Connected · Live sync active (${state.displayName ?: state.email ?: "signed in"})"
                        state.signedIn -> "Signed in as ${state.displayName ?: state.email ?: "account"}"
                        state.configured -> "Sign in or create an OpenMusic account to sync playlists, liked songs, settings, and history."
                        else -> "This build has no OpenMusic Cloud server. Configure a custom Supabase server below."
                    },
                    style = MaterialTheme.typography.bodyMedium,
                    color = MaterialTheme.colorScheme.onSurfaceVariant,
                )

                TextButton(onClick = { advanced = !advanced }) {
                    Text(if (advanced) "Hide custom server" else "Custom server (advanced)")
                }
                if (advanced) {
                    OutlinedTextField(
                        value = url,
                        onValueChange = { url = it },
                        label = { Text("Supabase URL") },
                        singleLine = true,
                        modifier = Modifier.fillMaxWidth(),
                    )
                    OutlinedTextField(
                        value = anonKey,
                        onValueChange = { anonKey = it },
                        label = { Text("Anon / Publishable Key") },
                        singleLine = true,
                        visualTransformation = PasswordVisualTransformation(),
                        modifier = Modifier.fillMaxWidth(),
                    )
                    OutlinedButton(
                        onClick = {
                            CloudSync.configure(url, anonKey)
                            statusNote = "Saved custom server"
                        },
                        enabled = !busy && url.isNotBlank() && anonKey.isNotBlank(),
                        modifier = Modifier.fillMaxWidth(),
                    ) {
                        Text("Save Custom Server")
                    }
                }

                if (state.signedIn) {
                    Row(horizontalArrangement = Arrangement.spacedBy(8.dp), modifier = Modifier.fillMaxWidth()) {
                        Button(
                            onClick = { CloudSync.syncNow() },
                            enabled = !state.syncing,
                            modifier = Modifier.weight(1f),
                        ) {
                            Text(if (state.syncing) "Syncing…" else "Sync Now")
                        }
                        OutlinedButton(
                            onClick = {
                                CloudSync.signOut()
                                statusNote = "Signed out"
                            },
                            modifier = Modifier.weight(1f),
                        ) {
                            Text("Sign Out")
                        }
                    }
                } else if (state.needsOtp) {
                    // Supabase mailed a 6-digit code: confirm it here, inline.
                    Text(
                        "Verify your email",
                        style = MaterialTheme.typography.titleSmall,
                    )
                    Text(
                        "We emailed a 6-digit code to ${state.pendingEmail ?: state.email ?: email}. Enter it to finish signing in.",
                        style = MaterialTheme.typography.bodySmall,
                        color = MaterialTheme.colorScheme.onSurfaceVariant,
                    )
                    OutlinedTextField(
                        value = otp,
                        onValueChange = { entered -> otp = entered.filter { it.isDigit() }.take(6) },
                        label = { Text("6-digit code") },
                        singleLine = true,
                        keyboardOptions = androidx.compose.foundation.text.KeyboardOptions(
                            keyboardType = androidx.compose.ui.text.input.KeyboardType.Number,
                        ),
                        modifier = Modifier.fillMaxWidth(),
                    )
                    Button(
                        onClick = {
                            busy = true
                            statusNote = null
                            scope.launch {
                                val res = CloudSync.verifyEmail(state.pendingEmail ?: email, otp)
                                busy = false
                                statusNote = res.fold(
                                    onSuccess = { "Email verified and synced" },
                                    onFailure = { it.message ?: "Invalid or expired code" },
                                )
                            }
                        },
                        enabled = !busy && otp.length == 6,
                        modifier = Modifier.fillMaxWidth(),
                    ) {
                        Text(if (busy) "Verifying…" else "Verify & Sign In")
                    }
                    Row(horizontalArrangement = Arrangement.spacedBy(8.dp), modifier = Modifier.fillMaxWidth()) {
                        OutlinedButton(
                            onClick = {
                                busy = true
                                statusNote = null
                                scope.launch {
                                    val res = CloudSync.resendOtp(state.pendingEmail ?: email)
                                    busy = false
                                    res.fold(
                                        onSuccess = {
                                            resendAt = System.currentTimeMillis() + 60_000
                                            statusNote = "New code sent"
                                        },
                                        onFailure = { statusNote = it.message ?: "Couldn't resend the code" },
                                    )
                                }
                            },
                            enabled = !busy && resendIn == 0L,
                            modifier = Modifier.weight(1f),
                        ) {
                            Text(if (resendIn > 0L) "Resend in ${resendIn}s" else "Resend code")
                        }
                        OutlinedButton(
                            onClick = {
                                otp = ""
                                statusNote = null
                                CloudSync.backFromOtp()
                            },
                            enabled = !busy,
                            modifier = Modifier.weight(1f),
                        ) {
                            Text("Change email")
                        }
                    }
                } else {
                    OutlinedTextField(
                        value = displayName,
                        onValueChange = { displayName = it },
                        label = { Text("Display name (for new accounts)") },
                        singleLine = true,
                        modifier = Modifier.fillMaxWidth(),
                    )
                    OutlinedTextField(
                        value = email,
                        onValueChange = { email = it },
                        label = { Text("Email") },
                        singleLine = true,
                        modifier = Modifier.fillMaxWidth(),
                    )
                    OutlinedTextField(
                        value = password,
                        onValueChange = { password = it },
                        label = { Text("Password") },
                        singleLine = true,
                        visualTransformation = PasswordVisualTransformation(),
                        modifier = Modifier.fillMaxWidth(),
                    )
                    Row(horizontalArrangement = Arrangement.spacedBy(8.dp), modifier = Modifier.fillMaxWidth()) {
                        Button(
                            onClick = {
                                busy = true
                                statusNote = null
                                if (url.isNotBlank() && anonKey.isNotBlank()) CloudSync.configure(url, anonKey)
                                scope.launch {
                                    val res = CloudSync.signIn(email, password)
                                    busy = false
                                    statusNote = res.fold(
                                        onSuccess = { "Signed in and synced" },
                                        onFailure = { it.message ?: "Sign-in failed" },
                                    )
                                }
                            },
                            enabled = !busy && email.isNotBlank() && password.isNotBlank(),
                            modifier = Modifier.weight(1f),
                        ) {
                            Text("Sign In")
                        }
                        OutlinedButton(
                            onClick = {
                                busy = true
                                statusNote = null
                                if (url.isNotBlank() && anonKey.isNotBlank()) CloudSync.configure(url, anonKey)
                                scope.launch {
                                    val res = CloudSync.signUp(email, password, displayName)
                                    busy = false
                                    statusNote = res.fold(
                                        onSuccess = { signedInNow ->
                                            if (signedInNow) "Account created and synced"
                                            else "Check your email to confirm, then sign in"
                                        },
                                        onFailure = { it.message ?: "Sign-up failed" },
                                    )
                                }
                            },
                            enabled = !busy && email.isNotBlank() && password.isNotBlank(),
                            modifier = Modifier.weight(1f),
                        ) {
                            Text("Sign Up")
                        }
                    }
                }

                (statusNote ?: state.error)?.let { msg ->
                    Text(msg, style = MaterialTheme.typography.bodySmall, color = MaterialTheme.colorScheme.primary)
                }
            }
        },
        confirmButton = {
            TextButton(onClick = onDismiss) { Text("Close") }
        },
    )
}
