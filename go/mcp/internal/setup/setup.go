package setup

import (
	"bytes"
	"encoding/json"
	"errors"
	"fmt"
	"os"
	"os/exec"
	"path/filepath"
	"regexp"
	"runtime"
	"slices"
	"strings"

	"github.com/getminga/minga/go/mcp/internal/bridge"
)

// Known harness identifiers in display order.
var AllHarnessIDs = []string{"claude", "codex", "antigravity", "pi", "omp", "cursor", "json"}

// Deps abstracts OS/environment calls for deterministic unit testing.
type Deps struct {
	LookupPath  func(file string) (string, error)
	UserHomeDir func() (string, error)
	Getwd       func() (string, error)
	Executable  func() (string, error)
	Getenv      func(key string) string
	Stat        func(name string) (os.FileInfo, error)
	RunCmd      func(dir string, name string, args ...string) ([]byte, error)
	GOOS        string
	EUID        uint32
}

// DefaultDeps returns production OS dependencies.
func DefaultDeps() Deps {
	return Deps{
		LookupPath: func(file string) (string, error) {
			return lookupPathWithFallback(file, exec.LookPath, os.UserHomeDir, os.Stat)
		},
		UserHomeDir: os.UserHomeDir,
		Getwd:       os.Getwd,
		Executable:  os.Executable,
		Getenv:      os.Getenv,
		Stat:        os.Stat,
		RunCmd: func(dir string, name string, args ...string) ([]byte, error) {
			cmd := exec.Command(name, args...)
			if dir != "" {
				cmd.Dir = dir
			}
			return cmd.CombinedOutput()
		},
		GOOS: runtime.GOOS,
		EUID: uint32(os.Geteuid()),
	}
}

func (d Deps) withDefaults() Deps {
	def := DefaultDeps()
	if d.LookupPath == nil {
		d.LookupPath = def.LookupPath
	}
	if d.UserHomeDir == nil {
		d.UserHomeDir = def.UserHomeDir
	}
	if d.Getwd == nil {
		d.Getwd = def.Getwd
	}
	if d.Executable == nil {
		d.Executable = def.Executable
	}
	if d.Getenv == nil {
		d.Getenv = def.Getenv
	}
	if d.Stat == nil {
		d.Stat = def.Stat
	}
	if d.RunCmd == nil {
		d.RunCmd = def.RunCmd
	}
	if d.GOOS == "" {
		d.GOOS = def.GOOS
	}
	return d
}

// SetupOptions configures `minga-mcp setup`.
type SetupOptions struct {
	Targets       []string
	Scope         string // "user" or "project"; empty uses default ("user", or "project" if only "json" target)
	Apply         bool
	ProjectDir    string
	MingaBin      string
	ConfigPath    string
	ExplicitScope bool
}

// DoctorOptions configures `minga-mcp doctor`.
type DoctorOptions struct {
	ProjectDir string
	RuntimeDir string
	MingaBin   string
	ConfigPath string
}

// ConfigStatus describes Minga's `:mcp_server` configuration state.
type ConfigStatus struct {
	Path            string   `json:"path"`
	Exists          bool     `json:"exists"`
	AdditionalPaths []string `json:"additional_paths,omitempty"`
	MCPServer       string   `json:"mcp_server"`
	Configured      bool     `json:"configured"`
	Enabled         bool     `json:"enabled"`
	Source          string   `json:"source"`
}

// HarnessReport describes detection, target location, registration state, and action result for one harness.
type HarnessReport struct {
	ID               string         `json:"id"`
	Name             string         `json:"name"`
	Kind             string         `json:"kind"`
	Detected         bool           `json:"detected"`
	CLIAvailable     bool           `json:"cli_available"`
	CLIPath          string         `json:"cli_path,omitempty"`
	Scopes           []string       `json:"scopes"`
	SelectedScope    string         `json:"selected_scope"`
	Target           string         `json:"target"`
	Command          string         `json:"command,omitempty"`
	Args             []string       `json:"args,omitempty"`
	Registered       bool           `json:"registered"`
	RegisteredScopes []string       `json:"registered_scopes,omitempty"`
	Status           string         `json:"status"`
	Snippet          map[string]any `json:"snippet,omitempty"`
	Error            string         `json:"error,omitempty"`
}

// SetupReport is the structured result of `minga-mcp setup`.
type SetupReport struct {
	OK         bool            `json:"ok"`
	Applied    bool            `json:"applied"`
	Scope      string          `json:"scope"`
	ProjectDir string          `json:"project_dir"`
	MingaBin   string          `json:"minga_bin"`
	Config     ConfigStatus    `json:"config"`
	Harnesses  []HarnessReport `json:"harnesses"`
}

// DoctorReport is the structured result of `minga-mcp doctor`.
type DoctorReport struct {
	OK            bool               `json:"ok"`
	MingaBin      string             `json:"minga_bin,omitempty"`
	MingaBinError string             `json:"minga_bin_error,omitempty"`
	Config        ConfigStatus       `json:"config"`
	RuntimeDir    string             `json:"runtime_dir"`
	Instances     []bridge.Candidate `json:"instances"`
	Harnesses     []HarnessReport    `json:"harnesses"`
	Warnings      []string           `json:"warnings"`
}

// IsKnownHarness reports whether id is a supported setup target.
func IsKnownHarness(id string) bool {
	return slices.Contains(AllHarnessIDs, id)
}

// ResolveMingaBinary resolves the `minga` CLI executable path across overrides, bundle layout, source checkout, and PATH.
func ResolveMingaBinary(override string, deps Deps) (string, error) {
	deps = deps.withDefaults()

	if override != "" {
		expanded := expandPath(override, deps)
		if isExecutableFile(expanded, deps.Stat) {
			return expanded, nil
		}
		return "", fmt.Errorf("specified --minga-bin is not an executable file: %s", expanded)
	}

	if envBin := strings.TrimSpace(deps.Getenv("MINGA_BIN")); envBin != "" {
		expanded := expandPath(envBin, deps)
		if isExecutableFile(expanded, deps.Stat) {
			return expanded, nil
		}
		return "", fmt.Errorf("MINGA_BIN is not an executable file: %s", expanded)
	}

	if exePath, err := deps.Executable(); err == nil && exePath != "" {
		candidates := executableRelativeMingaCandidates(exePath)
		if resolved, symErr := filepath.EvalSymlinks(exePath); symErr == nil && resolved != exePath {
			candidates = append(candidates, executableRelativeMingaCandidates(resolved)...)
		}
		for _, candidate := range candidates {
			if isExecutableFile(candidate, deps.Stat) {
				return filepath.Clean(candidate), nil
			}
		}
	}

	if pathBin, err := deps.LookupPath("minga"); err == nil && pathBin != "" {
		if abs, absErr := filepath.Abs(pathBin); absErr == nil {
			return filepath.Clean(abs), nil
		}
		return filepath.Clean(pathBin), nil
	}

	if deps.GOOS == "darwin" {
		home, _ := deps.UserHomeDir()
		var macCandidates []string
		if appPath := strings.TrimSpace(deps.Getenv("MINGA_APP_PATH")); appPath != "" {
			macCandidates = append(macCandidates, filepath.Join(expandPath(appPath, deps), "Contents", "Resources", "bin", "minga"))
		}
		macCandidates = append(macCandidates, "/Applications/Minga.app/Contents/Resources/bin/minga")
		if home != "" {
			macCandidates = append(macCandidates, filepath.Join(home, "Applications", "Minga.app", "Contents", "Resources", "bin", "minga"))
		}
		for _, candidate := range macCandidates {
			if isExecutableFile(candidate, deps.Stat) {
				return filepath.Clean(candidate), nil
			}
		}
	}

	return "", errors.New("could not locate minga executable; pass --minga-bin, set MINGA_BIN, or add minga to PATH")
}

func executableRelativeMingaCandidates(exePath string) []string {
	cleanExe := filepath.Clean(exePath)
	exeDir := filepath.Dir(cleanExe)
	var candidates []string

	// 1. Sibling inside Minga.app/Contents/Resources/bin/ or bin directory.
	candidates = append(candidates, filepath.Join(exeDir, "minga"))

	// 2. macOS bundle release priv: .../Contents/Resources/release/lib/minga-*/priv/minga-mcp -> .../Contents/Resources/bin/minga
	if idx := strings.Index(cleanExe, string(filepath.Separator)+"Contents"+string(filepath.Separator)+"Resources"+string(filepath.Separator)); idx >= 0 {
		resourcesDir := cleanExe[:idx+len(string(filepath.Separator)+"Contents"+string(filepath.Separator)+"Resources")]
		candidates = append(candidates, filepath.Join(resourcesDir, "bin", "minga"))
	}

	// 3. Source checkout: <root>/priv/minga-mcp -> <root>/bin/minga
	if filepath.Base(exeDir) == "priv" {
		root := filepath.Dir(exeDir)
		candidates = append(candidates, filepath.Join(root, "bin", "minga"))

		// 4. Standalone release: <prefix>/lib/minga/lib/minga-<ver>/priv/minga-mcp -> <prefix>/bin/minga or <release>/launchers/minga
		if filepath.Base(filepath.Dir(root)) == "lib" {
			releaseRoot := filepath.Dir(filepath.Dir(root))
			prefix := filepath.Dir(filepath.Dir(releaseRoot))
			candidates = append(candidates,
				filepath.Join(prefix, "bin", "minga"),
				filepath.Join(releaseRoot, "launchers", "minga"),
			)
		}
	}

	return candidates
}

func isExecutableFile(path string, statFn func(string) (os.FileInfo, error)) bool {
	if path == "" {
		return false
	}
	info, err := statFn(path)
	if err != nil || info.IsDir() {
		return false
	}
	return info.Mode()&0o111 != 0
}

func expandPath(path string, deps Deps) string {
	if path == "~" || strings.HasPrefix(path, "~/") {
		if home, err := deps.UserHomeDir(); err == nil && home != "" {
			if path == "~" {
				path = home
			} else {
				path = filepath.Join(home, path[2:])
			}
		}
	}
	abs, err := filepath.Abs(path)
	if err != nil {
		return filepath.Clean(path)
	}
	return filepath.Clean(abs)
}

// RunSetup inspects harnesses and optionally applies Minga MCP server registration.
func RunSetup(opts SetupOptions, deps Deps) (SetupReport, error) {
	deps = deps.withDefaults()

	mingaBin, err := ResolveMingaBinary(opts.MingaBin, deps)
	if err != nil {
		return SetupReport{}, err
	}

	projectDir, err := resolveProjectDir(opts.ProjectDir, deps)
	if err != nil {
		return SetupReport{}, err
	}

	scope, targets, err := normalizeSetupScopeAndTargets(opts)
	if err != nil {
		return SetupReport{}, err
	}

	home, _ := deps.UserHomeDir()
	cfg := InspectConfig(opts.ConfigPath, projectDir, home, deps)

	if !opts.Apply {
		var reports []HarnessReport
		for _, id := range targets {
			hScope := effectiveHarnessScope(id, scope, opts.ExplicitScope)
			reports = append(reports, inspectHarness(id, hScope, projectDir, home, mingaBin, deps))
		}
		return SetupReport{
			OK:         true,
			Applied:    false,
			Scope:      scope,
			ProjectDir: projectDir,
			MingaBin:   mingaBin,
			Config:     cfg,
			Harnesses:  reports,
		}, nil
	}

	// Apply mode.
	explicitTargets := len(opts.Targets) > 0
	var reports []HarnessReport
	allOK := true
	appliedAny := false

	for _, id := range targets {
		hScope := effectiveHarnessScope(id, scope, opts.ExplicitScope)
		rep := inspectHarness(id, hScope, projectDir, home, mingaBin, deps)

		if !explicitTargets && !rep.Detected {
			continue
		}

		if !supportsScope(id, hScope) {
			if explicitTargets {
				rep.Status = "failed"
				rep.Error = fmt.Sprintf("%s does not support --scope %s (supported: %s)", id, hScope, strings.Join(rep.Scopes, ", "))
				allOK = false
				reports = append(reports, rep)
			} else {
				rep.Status = "skipped"
				reports = append(reports, rep)
			}
			continue
		}

		appliedAny = true
		if applyErr := applyHarnessRegistration(id, hScope, projectDir, home, mingaBin, &rep, deps); applyErr != nil {
			rep.Status = "failed"
			rep.Error = applyErr.Error()
			allOK = false
		} else {
			rep.Status = "configured"
			rep.Registered = true
			if !slices.Contains(rep.RegisteredScopes, hScope) {
				rep.RegisteredScopes = append(rep.RegisteredScopes, hScope)
			}
		}
		reports = append(reports, rep)
	}

	if !explicitTargets && !appliedAny {
		return SetupReport{
			OK:         false,
			Applied:    true,
			Scope:      scope,
			ProjectDir: projectDir,
			MingaBin:   mingaBin,
			Config:     cfg,
			Harnesses:  reports,
		}, errors.New("no supported harnesses detected; specify a target (claude, codex, pi, omp, cursor, or json)")
	}

	return SetupReport{
		OK:         allOK,
		Applied:    true,
		Scope:      scope,
		ProjectDir: projectDir,
		MingaBin:   mingaBin,
		Config:     cfg,
		Harnesses:  reports,
	}, nil
}

// RunDoctor inspects Minga MCP config, live verified instances, and external harness registrations.
func RunDoctor(opts DoctorOptions, deps Deps) (DoctorReport, error) {
	deps = deps.withDefaults()

	projectDir, err := resolveProjectDir(opts.ProjectDir, deps)
	if err != nil {
		return DoctorReport{}, err
	}

	home, _ := deps.UserHomeDir()
	cfg := InspectConfig(opts.ConfigPath, projectDir, home, deps)

	mingaBin, binErr := ResolveMingaBinary(opts.MingaBin, deps)
	mingaBinErrMsg := ""
	if binErr != nil {
		mingaBinErrMsg = binErr.Error()
	}

	runtimeDir := bridge.ResolveRuntimeDir(opts.RuntimeDir, deps.EUID)
	discovered, discErr := bridge.Discover(runtimeDir, deps.EUID)

	instances := make([]bridge.Candidate, 0, len(discovered))
	for _, inst := range discovered {
		instances = append(instances, inst.ToCandidate())
	}

	harnesses := make([]HarnessReport, 0, len(AllHarnessIDs))
	registeredCount := 0
	for _, id := range AllHarnessIDs {
		defaultScope := "user"
		if id == "json" {
			defaultScope = "project"
		}
		rep := inspectHarness(id, defaultScope, projectDir, home, mingaBin, deps)
		if rep.Registered {
			registeredCount++
		}
		harnesses = append(harnesses, rep)
	}

	var warnings []string
	if discErr != nil {
		warnings = append(warnings, fmt.Sprintf("runtime directory check failed (%s): %v", runtimeDir, discErr))
	}
	if binErr != nil {
		warnings = append(warnings, mingaBinErrMsg)
	}
	if !cfg.Enabled {
		warnings = append(warnings, fmt.Sprintf("Minga :mcp_server is %s; enable it with `set :mcp_server, :read_only` (or `:sessions`) in %s or launch with --mcp-server read_only", cfg.MCPServer, cfg.Path))
	}
	if len(instances) == 0 {
		warnings = append(warnings, "No live Minga instances are currently advertising an MCP socket")
	}
	if registeredCount == 0 {
		warnings = append(warnings, "Minga is not registered in any detected external harness; run `minga mcp setup --apply`")
	}

	return DoctorReport{
		OK:            discErr == nil,
		MingaBin:      mingaBin,
		MingaBinError: mingaBinErrMsg,
		Config:        cfg,
		RuntimeDir:    runtimeDir,
		Instances:     instances,
		Harnesses:     harnesses,
		Warnings:      warnings,
	}, nil
}

func resolveProjectDir(explicit string, deps Deps) (string, error) {
	if explicit != "" {
		abs := expandPath(explicit, deps)
		if canonical, err := bridge.CanonicalPath(abs); err == nil {
			return canonical, nil
		}
		return abs, nil
	}
	pwd, err := deps.Getwd()
	if err != nil {
		return "", fmt.Errorf("could not determine working directory: %w", err)
	}
	if canonical, err := bridge.CanonicalPath(pwd); err == nil {
		return canonical, nil
	}
	return filepath.Clean(pwd), nil
}

func normalizeSetupScopeAndTargets(opts SetupOptions) (string, []string, error) {
	targets := opts.Targets
	if len(targets) == 0 {
		targets = AllHarnessIDs
	} else {
		seen := make(map[string]bool, len(targets))
		deduped := make([]string, 0, len(targets))
		for _, raw := range targets {
			id := strings.ToLower(strings.TrimSpace(raw))
			if !IsKnownHarness(id) {
				return "", nil, fmt.Errorf("unknown harness %q; expected one of: %s", raw, strings.Join(AllHarnessIDs, ", "))
			}
			if !seen[id] {
				seen[id] = true
				deduped = append(deduped, id)
			}
		}
		targets = deduped
	}

	scope := strings.ToLower(strings.TrimSpace(opts.Scope))
	if scope == "" {
		if len(targets) == 1 && targets[0] == "json" {
			scope = "project"
		} else {
			scope = "user"
		}
	}
	if scope != "user" && scope != "project" {
		return "", nil, fmt.Errorf("invalid --scope %q; expected user or project", opts.Scope)
	}
	return scope, targets, nil
}

func effectiveHarnessScope(id string, requestedScope string, explicitScope bool) string {
	if !explicitScope && id == "json" {
		return "project"
	}
	if !explicitScope && id == "codex" {
		return "user"
	}
	return requestedScope
}

func supportsScope(id string, scope string) bool {
	switch id {
	case "codex":
		return scope == "user"
	case "json":
		return scope == "project"
	default:
		return scope == "user" || scope == "project"
	}
}

func inspectHarness(id string, scope string, projectDir string, home string, mingaBin string, deps Deps) HarnessReport {
	displayBin := mingaBin
	if displayBin == "" {
		displayBin = "minga"
	}

	switch id {
	case "claude":
		cliPath, _ := deps.LookupPath("claude")
		userPath := ""
		if home != "" {
			userPath = filepath.Join(home, ".claude.json")
		}
		projectPath := filepath.Join(projectDir, ".mcp.json")
		detected := cliPath != "" || pathExists(userPath, deps.Stat) || (home != "" && pathExists(filepath.Join(home, ".claude"), deps.Stat))
		regScopes := checkRegisteredScopes(map[string]string{"user": userPath, "project": projectPath}, checkJSONRegistered)
		target := userPath
		if scope == "project" {
			target = projectPath
		}
		args := []string{"mcp", "add", "--scope", scope, "minga", "--", displayBin, "mcp"}
		return HarnessReport{
			ID:               "claude",
			Name:             "Claude Code",
			Kind:             "cli",
			Detected:         detected,
			CLIAvailable:     cliPath != "",
			CLIPath:          cliPath,
			Scopes:           []string{"user", "project"},
			SelectedScope:    scope,
			Target:           target,
			Command:          formatShellCommand("claude", args),
			Args:             append([]string{"claude"}, args...),
			Registered:       len(regScopes) > 0,
			RegisteredScopes: regScopes,
			Status:           "planned",
		}

	case "codex":
		cliPath, _ := deps.LookupPath("codex")
		codexHome := strings.TrimSpace(deps.Getenv("CODEX_HOME"))
		if codexHome == "" && home != "" {
			codexHome = filepath.Join(home, ".codex")
		}
		userPath := ""
		if codexHome != "" {
			userPath = filepath.Join(codexHome, "config.toml")
		}
		detected := cliPath != "" || (codexHome != "" && pathExists(codexHome, deps.Stat))
		var regScopes []string
		if userPath != "" && checkCodexRegistered(userPath) {
			regScopes = []string{"user"}
		}
		args := []string{"mcp", "add", "minga", "--", displayBin, "mcp"}
		return HarnessReport{
			ID:               "codex",
			Name:             "Codex",
			Kind:             "cli",
			Detected:         detected,
			CLIAvailable:     cliPath != "",
			CLIPath:          cliPath,
			Scopes:           []string{"user"},
			SelectedScope:    scope,
			Target:           userPath,
			Command:          formatShellCommand("codex", args),
			Args:             append([]string{"codex"}, args...),
			Registered:       len(regScopes) > 0,
			RegisteredScopes: regScopes,
			Status:           "planned",
		}

	case "pi":
		cliPath, _ := deps.LookupPath("pi")
		piDir := strings.TrimSpace(deps.Getenv("PI_CODING_AGENT_DIR"))
		if piDir == "" && home != "" {
			piDir = filepath.Join(home, ".pi", "agent")
		}
		userPath := ""
		if piDir != "" {
			userPath = filepath.Join(piDir, "mcp.json")
		}
		projectPiPath := filepath.Join(projectDir, ".pi", "mcp.json")
		projectRootPath := filepath.Join(projectDir, ".mcp.json")
		detected := cliPath != "" || (piDir != "" && pathExists(piDir, deps.Stat)) || pathExists(filepath.Join(projectDir, ".pi"), deps.Stat)
		var regScopes []string
		if userPath != "" && checkJSONRegistered(userPath) {
			regScopes = append(regScopes, "user")
		}
		if checkJSONRegistered(projectPiPath) || checkJSONRegistered(projectRootPath) {
			regScopes = append(regScopes, "project")
		}
		target := userPath
		if scope == "project" {
			target = projectPiPath
		}
		args := []string{"mcp", "add", "--scope", scope, "minga", "--", displayBin, "mcp"}
		return HarnessReport{
			ID:               "pi",
			Name:             "pi",
			Kind:             "cli",
			Detected:         detected,
			CLIAvailable:     cliPath != "",
			CLIPath:          cliPath,
			Scopes:           []string{"user", "project"},
			SelectedScope:    scope,
			Target:           target,
			Command:          formatShellCommand("pi", args),
			Args:             append([]string{"pi"}, args...),
			Registered:       len(regScopes) > 0,
			RegisteredScopes: regScopes,
			Status:           "planned",
		}

	case "omp":
		cliPath, _ := deps.LookupPath("omp")
		userDir := ""
		userPath := ""
		if home != "" {
			userDir = filepath.Join(home, ".omp")
			userPath = filepath.Join(userDir, "agent", "mcp.json")
		}
		projectPath := filepath.Join(projectDir, ".omp", "mcp.json")
		detected := cliPath != "" || (userDir != "" && pathExists(userDir, deps.Stat)) || pathExists(filepath.Join(projectDir, ".omp"), deps.Stat)
		regScopes := checkRegisteredScopes(map[string]string{"user": userPath, "project": projectPath}, checkJSONRegistered)
		target := userPath
		if scope == "project" {
			target = projectPath
		}
		return HarnessReport{
			ID:               "omp",
			Name:             "omp",
			Kind:             "json",
			Detected:         detected,
			CLIAvailable:     cliPath != "",
			CLIPath:          cliPath,
			Scopes:           []string{"user", "project"},
			SelectedScope:    scope,
			Target:           target,
			Registered:       len(regScopes) > 0,
			RegisteredScopes: regScopes,
			Status:           "planned",
			Snippet:          mingaMCPSnippet(displayBin),
		}

	case "antigravity":
		cliPath, _ := deps.LookupPath("agy")
		userDir := ""
		userPath := ""
		if home != "" {
			userDir = filepath.Join(home, ".gemini", "antigravity")
			userPath = filepath.Join(home, ".gemini", "config", "mcp_config.json")
		}
		projectPath := filepath.Join(projectDir, ".agents", "mcp_config.json")
		appInstalled := deps.GOOS == "darwin" && pathExists("/Applications/Antigravity.app", deps.Stat)
		detected := cliPath != "" || appInstalled || (userDir != "" && pathExists(userDir, deps.Stat)) || (userPath != "" && pathExists(userPath, deps.Stat)) || pathExists(projectPath, deps.Stat)
		regScopes := checkRegisteredScopes(map[string]string{"user": userPath, "project": projectPath}, checkJSONRegistered)
		target := userPath
		if scope == "project" {
			target = projectPath
		}
		return HarnessReport{
			ID:               "antigravity",
			Name:             "Antigravity",
			Kind:             "json",
			Detected:         detected,
			CLIAvailable:     cliPath != "",
			CLIPath:          cliPath,
			Scopes:           []string{"user", "project"},
			SelectedScope:    scope,
			Target:           target,
			Registered:       len(regScopes) > 0,
			RegisteredScopes: regScopes,
			Status:           "planned",
			Snippet:          mingaMCPSnippet(displayBin),
		}

	case "cursor":
		cliPath, _ := deps.LookupPath("cursor")
		userDir := ""
		userPath := ""
		if home != "" {
			userDir = filepath.Join(home, ".cursor")
			userPath = filepath.Join(userDir, "mcp.json")
		}
		projectPath := filepath.Join(projectDir, ".cursor", "mcp.json")
		appInstalled := deps.GOOS == "darwin" && pathExists("/Applications/Cursor.app", deps.Stat)
		detected := cliPath != "" || appInstalled || (userDir != "" && pathExists(userDir, deps.Stat)) || pathExists(filepath.Join(projectDir, ".cursor"), deps.Stat)
		regScopes := checkRegisteredScopes(map[string]string{"user": userPath, "project": projectPath}, checkJSONRegistered)
		target := userPath
		if scope == "project" {
			target = projectPath
		}
		return HarnessReport{
			ID:               "cursor",
			Name:             "Cursor",
			Kind:             "json",
			Detected:         detected,
			CLIAvailable:     cliPath != "",
			CLIPath:          cliPath,
			Scopes:           []string{"user", "project"},
			SelectedScope:    scope,
			Target:           target,
			Registered:       len(regScopes) > 0,
			RegisteredScopes: regScopes,
			Status:           "planned",
			Snippet:          mingaMCPSnippet(displayBin),
		}

	default: // "json"
		projectPath := filepath.Join(projectDir, ".mcp.json")
		detected := pathExists(projectPath, deps.Stat)
		var regScopes []string
		if checkJSONRegistered(projectPath) {
			regScopes = []string{"project"}
		}
		return HarnessReport{
			ID:               "json",
			Name:             "Project .mcp.json",
			Kind:             "json",
			Detected:         detected,
			CLIAvailable:     false,
			Scopes:           []string{"project"},
			SelectedScope:    scope,
			Target:           projectPath,
			Registered:       len(regScopes) > 0,
			RegisteredScopes: regScopes,
			Status:           "planned",
			Snippet:          mingaMCPSnippet(displayBin),
		}
	}
}

func checkRegisteredScopes(scopePaths map[string]string, checkFn func(string) bool) []string {
	var out []string
	for _, scope := range []string{"user", "project"} {
		if path := scopePaths[scope]; path != "" && checkFn(path) {
			out = append(out, scope)
		}
	}
	return out
}

func applyHarnessRegistration(id string, scope string, projectDir string, home string, mingaBin string, rep *HarnessReport, deps Deps) error {
	switch id {
	case "claude", "codex", "pi":
		cliPath, err := deps.LookupPath(id)
		if err != nil || cliPath == "" {
			return fmt.Errorf("%s CLI not found on PATH", id)
		}
		runDir := ""
		if scope == "project" {
			runDir = projectDir
		}
		cliArgs := rep.Args[1:]
		output, runErr := deps.RunCmd(runDir, cliPath, cliArgs...)
		if runErr != nil {
			trimmed := strings.TrimSpace(string(output))
			if trimmed != "" {
				return fmt.Errorf("%s failed (%v): %s", id, runErr, trimmed)
			}
			return fmt.Errorf("%s failed: %w", id, runErr)
		}
		return nil

	case "antigravity", "omp", "cursor", "json":
		if rep.Target == "" {
			return fmt.Errorf("cannot resolve target path for %s", id)
		}
		dirMode := os.FileMode(0o755)
		if scope == "user" && home != "" && strings.HasPrefix(rep.Target, home+string(filepath.Separator)) {
			dirMode = 0o700
		}
		return ApplyJSONMerge(rep.Target, mingaBin, dirMode)

	default:
		return fmt.Errorf("unsupported harness %q", id)
	}
}

func mingaMCPSnippet(mingaBin string) map[string]any {
	return map[string]any{
		"mcpServers": map[string]any{
			"minga": map[string]any{
				"command": mingaBin,
				"args":    []string{"mcp"},
			},
		},
	}
}

// ApplyJSONMerge atomically updates ONLY `mcpServers.minga` in a JSON MCP config file,
// preserving all unrelated top-level keys and existing servers, and rejecting malformed JSON.
func ApplyJSONMerge(path string, mingaBin string, dirMode os.FileMode) error {
	targetPath := filepath.Clean(path)
	if info, lerr := os.Lstat(targetPath); lerr == nil && (info.Mode()&os.ModeSymlink) != 0 {
		if resolved, rerr := filepath.EvalSymlinks(targetPath); rerr == nil {
			targetPath = resolved
		}
	}

	perm := os.FileMode(0o600)
	var root map[string]any

	info, err := os.Stat(targetPath)
	switch {
	case err == nil:
		if info.IsDir() {
			return fmt.Errorf("target path is a directory: %s", targetPath)
		}
		perm = info.Mode().Perm()
		raw, readErr := os.ReadFile(targetPath)
		if readErr != nil {
			return fmt.Errorf("could not read %s: %w", targetPath, readErr)
		}
		if len(bytes.TrimSpace(raw)) == 0 {
			root = map[string]any{}
		} else {
			if unmarshalErr := json.Unmarshal(raw, &root); unmarshalErr != nil {
				return fmt.Errorf("malformed JSON in %s: %w", targetPath, unmarshalErr)
			}
			if root == nil {
				return fmt.Errorf("malformed JSON in %s: expected a JSON object", targetPath)
			}
		}
	case os.IsNotExist(err):
		if mkErr := os.MkdirAll(filepath.Dir(targetPath), dirMode); mkErr != nil {
			return fmt.Errorf("could not create parent directory for %s: %w", targetPath, mkErr)
		}
		root = map[string]any{}
	default:
		return fmt.Errorf("could not stat %s: %w", targetPath, err)
	}

	var servers map[string]any
	if existingServers, ok := root["mcpServers"]; ok && existingServers != nil {
		casted, isMap := existingServers.(map[string]any)
		if !isMap {
			return fmt.Errorf("malformed JSON in %s: mcpServers must be a JSON object", targetPath)
		}
		servers = casted
	} else {
		servers = map[string]any{}
	}

	servers["minga"] = map[string]any{
		"command": mingaBin,
		"args":    []string{"mcp"},
	}
	root["mcpServers"] = servers

	encoded, err := json.MarshalIndent(root, "", "  ")
	if err != nil {
		return fmt.Errorf("could not encode JSON for %s: %w", targetPath, err)
	}
	encoded = append(encoded, '\n')

	tmpFile, err := os.CreateTemp(filepath.Dir(targetPath), ".minga-mcp-*.tmp")
	if err != nil {
		return fmt.Errorf("could not create temp file for %s: %w", targetPath, err)
	}
	tmpPath := tmpFile.Name()
	cleanupTmp := func() {
		_ = tmpFile.Close()
		_ = os.Remove(tmpPath)
	}

	if err := tmpFile.Chmod(perm); err != nil {
		cleanupTmp()
		return fmt.Errorf("could not set permissions on %s: %w", tmpPath, err)
	}
	if _, err := tmpFile.Write(encoded); err != nil {
		cleanupTmp()
		return fmt.Errorf("could not write %s: %w", tmpPath, err)
	}
	if err := tmpFile.Sync(); err != nil {
		cleanupTmp()
		return fmt.Errorf("could not sync %s: %w", tmpPath, err)
	}
	if err := tmpFile.Close(); err != nil {
		_ = os.Remove(tmpPath)
		return fmt.Errorf("could not close %s: %w", tmpPath, err)
	}
	if err := os.Rename(tmpPath, targetPath); err != nil {
		_ = os.Remove(tmpPath)
		return fmt.Errorf("could not rename %s to %s: %w", tmpPath, targetPath, err)
	}
	return nil
}

func checkJSONRegistered(path string) bool {
	raw, err := os.ReadFile(path)
	if err != nil {
		return false
	}
	var root map[string]any
	if err := json.Unmarshal(raw, &root); err != nil || root == nil {
		return false
	}
	servers, ok := root["mcpServers"].(map[string]any)
	if !ok {
		return false
	}
	entry, exists := servers["minga"]
	return exists && entry != nil
}

var codexSectionRe = regexp.MustCompile(`^\s*\[\s*mcp_servers\.(?:minga|"minga"|'minga')\s*\]`)

func checkCodexRegistered(path string) bool {
	raw, err := os.ReadFile(path)
	if err != nil {
		return false
	}
	for _, line := range strings.Split(string(raw), "\n") {
		if codexSectionRe.MatchString(line) {
			return true
		}
	}
	return false
}

var elixirMCPServerRe = regexp.MustCompile(`^\s*(?:(?:Minga\.Config(?:\.Options)?|Options)\.)?set\s*\(?\s*:mcp_server\s*,\s*:(off|read_only|sessions)\b`)

// InspectConfig reads Minga's config files (never booting BEAM) to report `:mcp_server` mode.
func InspectConfig(explicitPath string, projectDir string, home string, deps Deps) ConfigStatus {
	deps = deps.withDefaults()

	var primaryPath string
	var filesToCheck []struct {
		path   string
		source string
	}

	if explicitPath != "" {
		primaryPath = expandPath(explicitPath, deps)
		filesToCheck = append(filesToCheck, struct {
			path   string
			source string
		}{path: primaryPath, source: filepath.Base(primaryPath)})
	} else {
		configDir := resolveMingaConfigDir(home, deps)
		primaryPath = filepath.Join(configDir, "config.exs")
		filesToCheck = append(filesToCheck, struct {
			path   string
			source string
		}{path: primaryPath, source: "config.exs"})
		if projectDir != "" {
			filesToCheck = append(filesToCheck, struct {
				path   string
				source string
			}{path: filepath.Join(projectDir, ".minga.exs"), source: ".minga.exs"})
		}
		filesToCheck = append(filesToCheck, struct {
			path   string
			source string
		}{path: filepath.Join(configDir, "gui_settings.exs"), source: "gui_settings.exs"})
	}

	status := ConfigStatus{
		Path:      primaryPath,
		Exists:    pathExists(primaryPath, deps.Stat),
		MCPServer: "off",
		Source:    "default",
	}

	for i, candidate := range filesToCheck {
		if i > 0 && pathExists(candidate.path, deps.Stat) {
			status.AdditionalPaths = append(status.AdditionalPaths, candidate.path)
		}
		if mode, found := scanElixirConfigForMCPServer(candidate.path); found {
			status.MCPServer = mode
			status.Configured = true
			status.Enabled = mode != "off"
			status.Source = candidate.source
		}
	}

	return status
}

func resolveMingaConfigDir(home string, deps Deps) string {
	if xdg := strings.TrimSpace(deps.Getenv("XDG_CONFIG_HOME")); xdg != "" {
		return filepath.Join(expandPath(xdg, deps), "minga")
	}
	if home == "" {
		return ".config/minga"
	}
	return filepath.Join(home, ".config", "minga")
}

func scanElixirConfigForMCPServer(path string) (string, bool) {
	raw, err := os.ReadFile(path)
	if err != nil {
		return "", false
	}
	mode := ""
	found := false
	for _, line := range strings.Split(string(raw), "\n") {
		if idx := strings.IndexByte(line, '#'); idx >= 0 {
			line = line[:idx]
		}
		if m := elixirMCPServerRe.FindStringSubmatch(line); len(m) == 2 {
			mode = m[1]
			found = true
		}
	}
	return mode, found
}

func pathExists(path string, statFn func(string) (os.FileInfo, error)) bool {
	if path == "" {
		return false
	}
	_, err := statFn(path)
	return err == nil
}

func formatShellCommand(bin string, args []string) string {
	parts := make([]string, 0, len(args)+1)
	parts = append(parts, shellQuote(bin))
	for _, arg := range args {
		parts = append(parts, shellQuote(arg))
	}
	return strings.Join(parts, " ")
}

func shellQuote(s string) string {
	if s == "" {
		return "''"
	}
	if !strings.ContainsAny(s, " \t\n'\"\\$`!*?()[]{}<>|;&") {
		return s
	}
	return "'" + strings.ReplaceAll(s, "'", `'\''`) + "'"
}

func lookupPathWithFallback(
	file string,
	lookPath func(string) (string, error),
	userHomeDir func() (string, error),
	statFn func(string) (os.FileInfo, error),
) (string, error) {
	if resolved, err := lookPath(file); err == nil && resolved != "" {
		return resolved, nil
	}

	if file == "" || strings.ContainsRune(file, filepath.Separator) {
		return "", exec.ErrNotFound
	}

	candidates := []string{
		"/opt/homebrew/bin",
		"/opt/homebrew/sbin",
		"/usr/local/bin",
	}

	if home, err := userHomeDir(); err == nil && home != "" {
		userDirs := []string{
			filepath.Join(home, ".local", "bin"),
			filepath.Join(home, ".bun", "bin"),
			filepath.Join(home, ".cargo", "bin"),
			filepath.Join(home, ".asdf", "shims"),
			filepath.Join(home, ".mise", "shims"),
			filepath.Join(home, ".volta", "bin"),
			filepath.Join(home, ".npm-global", "bin"),
			filepath.Join(home, ".yarn", "bin"),
			filepath.Join(home, "bin"),
			filepath.Join(home, "go", "bin"),
		}
		candidates = append(candidates, userDirs...)
	}

	for _, dir := range candidates {
		candidate := filepath.Join(dir, file)
		info, err := statFn(candidate)
		if err == nil && !info.IsDir() && info.Mode()&0o111 != 0 {
			return candidate, nil
		}
	}

	return "", exec.ErrNotFound
}
