package com.usagelimits.feature.credits

import android.content.Context
import androidx.lifecycle.ViewModel
import androidx.lifecycle.ViewModelProvider
import androidx.lifecycle.viewModelScope
import com.usagelimits.R
import com.usagelimits.core.di.AppContainer
import com.usagelimits.core.model.CreditProviderId
import com.usagelimits.core.model.ProviderRegion
import com.usagelimits.core.model.SignInGuidance
import com.usagelimits.feature.accounts.safeAccountMessage
import com.usagelimits.feature.accounts.text
import com.usagelimits.providers.credits.CreditError
import kotlinx.coroutines.CancellationException
import kotlinx.coroutines.flow.MutableStateFlow
import kotlinx.coroutines.flow.StateFlow
import kotlinx.coroutines.flow.asStateFlow
import kotlinx.coroutines.launch
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.withContext

sealed interface AddCreditState {
    data object Idle : AddCreditState
    /** The key is being tried against the provider; nothing is saved yet. */
    data object Validating : AddCreditState
    data class Failed(val message: String) : AddCreditState
    data class Added(val label: String) : AddCreditState
}

/** One add attempt: prove the key, then save it. A rejected key leaves nothing behind. */
class AddCreditViewModel(
    private val container: AppContainer,
    private val appContext: Context,
) : ViewModel() {

    private val _state = MutableStateFlow<AddCreditState>(AddCreditState.Idle)
    val state: StateFlow<AddCreditState> = _state.asStateFlow()

    fun submit(
        provider: CreditProviderId,
        key: String,
        label: String,
        region: ProviderRegion,
        teamId: String,
        lowThreshold: String,
    ) {
        if (_state.value == AddCreditState.Validating) return
        val threshold = parseThreshold(lowThreshold)
        if (threshold == ThresholdInput.Invalid) {
            _state.value = AddCreditState.Failed(appContext.getString(R.string.credit_error_threshold))
            return
        }
        _state.value = AddCreditState.Validating
        viewModelScope.launch {
            _state.value = try {
                val account = withContext(Dispatchers.Default) {
                    val account = container.creditAccounts.add(
                        provider = provider, key = key, label = label, region = region, teamId = teamId,
                        lowThreshold = (threshold as? ThresholdInput.Value)?.amount,
                    )
                    container.publication.cacheMoved()
                    account
                }
                AddCreditState.Added(account.label)
            } catch (e: CancellationException) {
                throw e
            } catch (e: CreditError) {
                val message = SignInGuidance.credit(provider, e)?.text(appContext.resources, provider.displayName, provider)
                    ?: safeAccountMessage(appContext.resources, provider.displayName, e.message.orEmpty())
                AddCreditState.Failed(message)
            } catch (e: Exception) {
                // Never e.message: it could carry anything. This is the only other way to fail.
                AddCreditState.Failed(appContext.getString(R.string.credit_error_save))
            }
        }
    }

    fun reset() {
        _state.value = AddCreditState.Idle
    }

    class Factory(
        private val container: AppContainer,
        private val appContext: Context,
    ) : ViewModelProvider.Factory {
        @Suppress("UNCHECKED_CAST")
        override fun <T : ViewModel> create(modelClass: Class<T>): T = AddCreditViewModel(container, appContext) as T
    }
}
