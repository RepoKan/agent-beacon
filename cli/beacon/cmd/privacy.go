package cmd

import (
	"encoding/json"
	"fmt"

	"github.com/spf13/cobra"

	"github.com/asymptote-labs/agent-beacon/cli/beacon/internal/endpoint/dashboard"
	"github.com/asymptote-labs/agent-beacon/cli/beacon/internal/endpoint/lifecycle"
	"github.com/asymptote-labs/agent-beacon/cli/beacon/internal/endpoint/schema"
	"github.com/asymptote-labs/agent-beacon/pkg/asymptoteobserve"
)

var privacyCmd = &cobra.Command{
	Use:   "privacy",
	Short: "Preview what Beacon forwards in Metadata-only mode",
}

var privacyPreviewCmd = &cobra.Command{
	Use:   "preview",
	Short: "Print original vs metadata-only projection for runtime events",
	RunE: func(cmd *cobra.Command, args []string) error {
		runtimeLog := lifecycle.ResolveRuntimeLog(privacyUser, privacyLogPath)
		logPath := runtimeLog.EffectiveLogPath
		total := 0
		changed := 0
		var sampleBefore, sampleAfter []byte
		err := dashboard.StreamEvents(logPath, func(e schema.Event) error {
			total++
			before, _ := json.Marshal(e)
			afterEv := e
			asymptoteobserve.StripToMetadata(&afterEv)
			after, _ := json.Marshal(afterEv)
			if string(before) != string(after) {
				changed++
				if sampleBefore == nil {
					sampleBefore = before
					sampleAfter = after
				}
			}
			return nil
		})
		if err != nil {
			return err
		}
		if privacyJSON {
			out := map[string]any{
				"events":  total,
				"changed": changed,
			}
			if sampleBefore != nil {
				out["sample_before"] = json.RawMessage(sampleBefore)
				out["sample_after"] = json.RawMessage(sampleAfter)
			}
			b, _ := json.MarshalIndent(out, "", "  ")
			fmt.Println(string(b))
			return nil
		}
		fmt.Printf("events: %d, changed by metadata-only projection: %d\n", total, changed)
		if sampleBefore != nil {
			fmt.Println("sample before:")
			fmt.Println(string(sampleBefore))
			fmt.Println("sample after:")
			fmt.Println(string(sampleAfter))
		}
		return nil
	},
}

var (
	privacyUser    bool
	privacyLogPath string
	privacyJSON    bool
)

func init() {
	privacyPreviewCmd.Flags().BoolVar(&privacyUser, "user", false, "use user-mode runtime log")
	privacyPreviewCmd.Flags().StringVar(&privacyLogPath, "log-path", "", "path to runtime log")
	privacyPreviewCmd.Flags().BoolVar(&privacyJSON, "json", false, "emit JSON")
	privacyCmd.AddCommand(privacyPreviewCmd)
	rootCmd.AddCommand(privacyCmd)
}
