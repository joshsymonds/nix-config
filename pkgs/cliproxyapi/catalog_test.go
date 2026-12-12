package cliproxy

import (
	"testing"

	"github.com/router-for-me/CLIProxyAPI/v8/internal/util"
	coreauth "github.com/router-for-me/CLIProxyAPI/v8/sdk/cliproxy/auth"
	"github.com/router-for-me/CLIProxyAPI/v8/sdk/config"
)

// Use the same lookup as the request handler, without starting any updater.
func TestPinnedCodexCatalog(t *testing.T) {
	const model = "gpt-6.3-astra"
	if providers := util.GetProviderName(model); len(providers) != 0 {
		t.Fatalf("providers without a client: %v", providers)
	}
	for _, plan := range []string{"free", "plus", "team", "pro"} {
		t.Run(plan, func(t *testing.T) {
			client := &coreauth.Auth{
				ID:         "catalog-test-" + plan,
				Provider:   "codex",
				Status:     coreauth.StatusActive,
				Attributes: map[string]string{"plan_type": plan},
			}
			t.Cleanup(func() { GlobalModelRegistry().UnregisterClient(client.ID) })
			service := &Service{cfg: &config.Config{}}
			service.registerModelsForAuth(t.Context(), client)
			providers := util.GetProviderName(model)
			if plan == "free" {
				if len(providers) != 0 {
					t.Fatalf("unexpected free-plan providers for %s: %v", model, providers)
				}
			} else if len(providers) != 1 || providers[0] != "codex" {
				t.Fatalf("providers for %s: %v, want [codex]", model, providers)
			}
		})
	}
}
