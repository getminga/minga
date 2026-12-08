package bridge

import (
	"encoding/json"
	"errors"
	"fmt"
	"net"
	"os"
	"path/filepath"
	"runtime"
	"sort"
	"strings"
	"syscall"
	"time"

	"golang.org/x/sys/unix"
)

const (
	// MaxDescriptorBytes is the maximum allowed size of a BEAM MCP descriptor file (8 KiB).
	MaxDescriptorBytes = 8192
	// MaxFrameBytes is the maximum allowed length of a BEAM AF_UNIX frame (128 KiB).
	MaxFrameBytes = 131_072
	// ProtocolVersion is the BEAM AF_UNIX wire protocol version.
	ProtocolVersion = 1
)

var (
	// ErrInvalidDescriptor indicates a descriptor failed structure or security checks.
	ErrInvalidDescriptor = errors.New("invalid descriptor")
	// ErrInsecureRuntimeDir indicates the MCP runtime directory failed ownership or permission checks.
	ErrInsecureRuntimeDir = errors.New("insecure runtime directory")
	// ErrSocketMissing indicates the descriptor's AF_UNIX socket does not exist.
	ErrSocketMissing = errors.New("socket missing")
	// ErrSocketDead indicates the descriptor's AF_UNIX socket refused connection.
	ErrSocketDead = errors.New("socket refused connection")
	// ErrSocketInsecure indicates the AF_UNIX socket failed ownership, type, or permission checks.
	ErrSocketInsecure = errors.New("insecure socket")
	// ErrSocketIdentityChanged indicates the socket's (st_dev, st_ino) changed after discovery or connect.
	ErrSocketIdentityChanged = errors.New("socket identity changed")
)

// Descriptor represents the JSON payload published by MingaEditor.MCP.Server.
type Descriptor struct {
	Version        int     `json:"version"`
	CoreInstanceID string  `json:"core_instance_id"`
	Socket         string  `json:"socket"`
	Token          string  `json:"token"`
	Mode           string  `json:"mode"`
	WorkspaceRoot  *string `json:"workspace_root"`
	PID            int     `json:"pid"`
	Platform       string  `json:"platform"`
}

// Candidate is the sanitized public view of a live Minga instance (never includes Token).
type Candidate struct {
	CoreInstanceID string  `json:"core_instance_id"`
	Mode           string  `json:"mode"`
	Platform       string  `json:"platform"`
	WorkspaceRoot  *string `json:"workspace_root"`
	PID            int     `json:"pid"`
	Descriptor     string  `json:"descriptor"`
	Socket         string  `json:"socket"`
}

// SocketInode pins the filesystem identity of an AF_UNIX socket across connect and requests.
type SocketInode struct {
	Dev uint64
	Ino uint64
}

// DiscoveredInstance is a validated, live Minga MCP endpoint ready for authentication.
type DiscoveredInstance struct {
	Desc                   Descriptor
	DescriptorPath         string
	CanonicalWorkspaceRoot string
	SocketInode            SocketInode
}

// ToCandidate returns a public Candidate summary without credentials.
func (d *DiscoveredInstance) ToCandidate() Candidate {
	return Candidate{
		CoreInstanceID: d.Desc.CoreInstanceID,
		Mode:           d.Desc.Mode,
		Platform:       d.Desc.Platform,
		WorkspaceRoot:  d.Desc.WorkspaceRoot,
		PID:            d.Desc.PID,
		Descriptor:     d.DescriptorPath,
		Socket:         d.Desc.Socket,
	}
}

// SelectOptions controls startup discovery and target selection.
type SelectOptions struct {
	InstanceID     string
	DescriptorPath string
	ProjectPath    string
	RuntimeDir     string
	WorkingDir     string
}

// SelectionError describes why startup selection did not resolve to one unique instance.
type SelectionError struct {
	Code       string      `json:"code"`
	Message    string      `json:"message"`
	RuntimeDir string      `json:"runtime_dir"`
	Candidates []Candidate `json:"candidates"`
}

func (e *SelectionError) Error() string {
	return fmt.Sprintf("%s: %s", e.Code, e.Message)
}

// ResolveRuntimeDir resolves the per-user MCP runtime directory matching MingaEditor.MCP.Server.resolve_runtime_dir/2.
func ResolveRuntimeDir(explicitOverride string, euid uint32) string {
	if explicitOverride != "" {
		return cleanAbs(explicitOverride)
	}
	if env := nonEmptyEnv("MINGA_MCP_RUNTIME_DIR"); env != "" {
		return cleanAbs(env)
	}
	if profile := nonEmptyEnv("MINGA_DEV_PROFILE"); profile != "" {
		return filepath.Join(cleanAbs(profile), "run", "mcp")
	}
	if runtime.GOOS == "darwin" {
		base := nonEmptyEnv("TMPDIR")
		if base == "" {
			base = os.TempDir()
		}
		return filepath.Join(strings.TrimRight(base, string(filepath.Separator)), "minga-mcp")
	}
	if xdg := nonEmptyEnv("XDG_RUNTIME_DIR"); xdg != "" {
		return filepath.Join(xdg, "minga", "mcp")
	}
	base := nonEmptyEnv("TMPDIR")
	if base == "" {
		base = os.TempDir()
	}
	return filepath.Join(base, fmt.Sprintf("minga-mcp-%d", euid))
}

func nonEmptyEnv(key string) string {
	val := os.Getenv(key)
	if val == "" {
		return ""
	}
	return val
}

func cleanAbs(path string) string {
	if strings.HasPrefix(path, "~") {
		if home, err := os.UserHomeDir(); err == nil {
			if path == "~" {
				path = home
			} else if strings.HasPrefix(path, "~/") {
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

// CanonicalPath resolves symlinks and cleans a path to match Minga.Project.Root.canonical_path/2.
func CanonicalPath(path string) (string, error) {
	if path == "" {
		return "", errors.New("empty path")
	}
	abs, err := filepath.Abs(path)
	if err != nil {
		return "", err
	}
	resolved, err := filepath.EvalSymlinks(abs)
	if err != nil {
		return "", err
	}
	return filepath.Clean(resolved), nil
}

// ValidatePrivateDir verifies via lstat that path is a non-symlink directory owned by euid with no group/other permissions.
func ValidatePrivateDir(path string, euid uint32, exactMode uint32) error {
	var st unix.Stat_t
	if err := unix.Lstat(path, &st); err != nil {
		return err
	}
	if (uint32(st.Mode) & unix.S_IFMT) != unix.S_IFDIR {
		return fmt.Errorf("%w: %s is not a directory", ErrInsecureRuntimeDir, path)
	}
	if st.Uid != euid {
		return fmt.Errorf("%w: %s owned by uid %d, expected %d", ErrInsecureRuntimeDir, path, st.Uid, euid)
	}
	perm := uint32(st.Mode) & 0o777
	if exactMode != 0 {
		if perm != exactMode {
			return fmt.Errorf("%w: %s mode %04o, expected %04o", ErrInsecureRuntimeDir, path, perm, exactMode)
		}
	} else if (perm & 0o077) != 0 {
		return fmt.Errorf("%w: %s has group/other permissions %04o", ErrInsecureRuntimeDir, path, perm)
	}
	return nil
}

// ValidateAndReadDescriptor opens descPath with O_NOFOLLOW, checks fstat (S_ISREG, 0o600, euid, <= 8192 bytes), and parses the descriptor JSON.
func ValidateAndReadDescriptor(descPath string, euid uint32, checkBaseName bool) (Descriptor, error) {
	var empty Descriptor
	if !filepath.IsAbs(descPath) {
		return empty, fmt.Errorf("%w: descriptor path must be absolute", ErrInvalidDescriptor)
	}
	parent := filepath.Dir(descPath)
	if err := ValidatePrivateDir(parent, euid, 0o700); err != nil {
		return empty, fmt.Errorf("%w: %v", ErrInvalidDescriptor, err)
	}

	fd, err := unix.Open(descPath, unix.O_RDONLY|unix.O_NOFOLLOW|unix.O_NONBLOCK, 0)
	if err != nil {
		return empty, fmt.Errorf("%w: open: %v", ErrInvalidDescriptor, err)
	}
	file := os.NewFile(uintptr(fd), descPath)
	defer file.Close()

	var st unix.Stat_t
	if err := unix.Fstat(fd, &st); err != nil {
		return empty, fmt.Errorf("%w: fstat: %v", ErrInvalidDescriptor, err)
	}
	if (uint32(st.Mode) & unix.S_IFMT) != unix.S_IFREG {
		return empty, fmt.Errorf("%w: not a regular file", ErrInvalidDescriptor)
	}
	if (uint32(st.Mode) & 0o777) != 0o600 {
		return empty, fmt.Errorf("%w: bad mode %04o", ErrInvalidDescriptor, uint32(st.Mode)&0o777)
	}
	if st.Uid != euid {
		return empty, fmt.Errorf("%w: bad owner uid %d", ErrInvalidDescriptor, st.Uid)
	}
	if st.Size <= 0 || st.Size > MaxDescriptorBytes {
		return empty, fmt.Errorf("%w: invalid size %d", ErrInvalidDescriptor, st.Size)
	}

	raw := make([]byte, MaxDescriptorBytes+1)
	total := 0
	for total < len(raw) {
		n, readErr := file.Read(raw[total:])
		total += n
		if readErr != nil {
			break
		}
	}
	if total == 0 || total > MaxDescriptorBytes {
		return empty, fmt.Errorf("%w: descriptor read size %d out of bounds", ErrInvalidDescriptor, total)
	}

	var desc Descriptor
	if err := json.Unmarshal(raw[:total], &desc); err != nil {
		return empty, fmt.Errorf("%w: json: %v", ErrInvalidDescriptor, err)
	}
	if err := validateDescriptorFields(descPath, &desc, checkBaseName); err != nil {
		return empty, err
	}
	return desc, nil
}

func validateDescriptorFields(descPath string, desc *Descriptor, checkBaseName bool) error {
	if desc.Version != ProtocolVersion {
		return fmt.Errorf("%w: unsupported version %d", ErrInvalidDescriptor, desc.Version)
	}
	if desc.CoreInstanceID == "" || strings.ContainsAny(desc.CoreInstanceID, "/\\") {
		return fmt.Errorf("%w: invalid core_instance_id", ErrInvalidDescriptor)
	}
	if checkBaseName && filepath.Base(descPath) != desc.CoreInstanceID+".json" {
		return fmt.Errorf("%w: filename does not match core_instance_id", ErrInvalidDescriptor)
	}
	if desc.Socket == "" || !filepath.IsAbs(desc.Socket) {
		return fmt.Errorf("%w: socket path must be absolute", ErrInvalidDescriptor)
	}
	if desc.Token == "" {
		return fmt.Errorf("%w: empty token", ErrInvalidDescriptor)
	}
	if desc.Mode != "read_only" && desc.Mode != "sessions" {
		return fmt.Errorf("%w: unsupported mode %q", ErrInvalidDescriptor, desc.Mode)
	}
	if desc.Platform == "" {
		return fmt.Errorf("%w: empty platform", ErrInvalidDescriptor)
	}
	if desc.PID <= 0 {
		return fmt.Errorf("%w: invalid pid %d", ErrInvalidDescriptor, desc.PID)
	}
	if desc.WorkspaceRoot != nil && *desc.WorkspaceRoot != "" && !filepath.IsAbs(*desc.WorkspaceRoot) {
		return fmt.Errorf("%w: workspace_root must be absolute", ErrInvalidDescriptor)
	}
	return nil
}

// ValidateSocket verifies the socket parent dir and the socket lstat (S_ISSOCK, 0o600, euid) and returns its (st_dev, st_ino).
func ValidateSocket(socketPath string, euid uint32) (SocketInode, error) {
	var zero SocketInode
	if !filepath.IsAbs(socketPath) {
		return zero, fmt.Errorf("%w: socket path must be absolute", ErrSocketInsecure)
	}
	if err := ValidatePrivateDir(filepath.Dir(socketPath), euid, 0); err != nil {
		return zero, fmt.Errorf("%w: socket parent: %v", ErrSocketInsecure, err)
	}
	var st unix.Stat_t
	if err := unix.Lstat(socketPath, &st); err != nil {
		if errors.Is(err, unix.ENOENT) {
			return zero, ErrSocketMissing
		}
		return zero, fmt.Errorf("%w: lstat: %v", ErrSocketInsecure, err)
	}
	if (uint32(st.Mode) & unix.S_IFMT) != unix.S_IFSOCK {
		return zero, fmt.Errorf("%w: not a unix socket", ErrSocketInsecure)
	}
	if (uint32(st.Mode) & 0o777) != 0o600 {
		return zero, fmt.Errorf("%w: bad socket mode %04o", ErrSocketInsecure, uint32(st.Mode)&0o777)
	}
	if st.Uid != euid {
		return zero, fmt.Errorf("%w: bad socket owner uid %d", ErrSocketInsecure, st.Uid)
	}
	return SocketInode{
		Dev: uint64(st.Dev),
		Ino: uint64(st.Ino),
	}, nil
}

// ProbeSocket validates the socket, performs a live AF_UNIX dial, verifies the inode did not change, and closes the probe connection.
func ProbeSocket(socketPath string, euid uint32) (SocketInode, error) {
	inode, err := ValidateSocket(socketPath, euid)
	if err != nil {
		return SocketInode{}, err
	}
	conn, err := net.DialTimeout("unix", socketPath, 2*time.Second)
	if err != nil {
		if errors.Is(err, syscall.ECONNREFUSED) {
			return SocketInode{}, ErrSocketDead
		}
		if os.IsNotExist(err) || errors.Is(err, syscall.ENOENT) {
			return SocketInode{}, ErrSocketMissing
		}
		return SocketInode{}, err
	}
	_ = conn.Close()

	inodeAfter, err := ValidateSocket(socketPath, euid)
	if err != nil {
		return SocketInode{}, err
	}
	if inodeAfter != inode {
		return SocketInode{}, ErrSocketIdentityChanged
	}
	return inode, nil
}

// Discover scans runtimeDir for live validated Minga MCP instances and cleans up dead descriptors owned by euid.
func Discover(runtimeDir string, euid uint32) ([]*DiscoveredInstance, error) {
	var st unix.Stat_t
	if err := unix.Lstat(runtimeDir, &st); err != nil {
		if errors.Is(err, unix.ENOENT) {
			return nil, nil
		}
		return nil, err
	}
	if err := ValidatePrivateDir(runtimeDir, euid, 0o700); err != nil {
		return nil, err
	}

	entries, err := os.ReadDir(runtimeDir)
	if err != nil {
		return nil, err
	}

	var instances []*DiscoveredInstance
	for _, entry := range entries {
		name := entry.Name()
		if !strings.HasSuffix(name, ".json") {
			continue
		}
		descPath := filepath.Join(runtimeDir, name)
		desc, err := ValidateAndReadDescriptor(descPath, euid, true)
		if err != nil {
			continue
		}

		inode, probeErr := ProbeSocket(desc.Socket, euid)
		if errors.Is(probeErr, ErrSocketMissing) {
			_ = unlinkDeadDescriptor(descPath, euid)
			continue
		}
		if errors.Is(probeErr, ErrSocketDead) {
			_ = unlinkDeadSocket(desc.Socket, euid)
			_ = unlinkDeadDescriptor(descPath, euid)
			continue
		}
		if probeErr != nil {
			continue
		}

		canonicalRoot := ""
		if desc.WorkspaceRoot != nil && *desc.WorkspaceRoot != "" {
			if c, err := CanonicalPath(*desc.WorkspaceRoot); err == nil {
				canonicalRoot = c
			} else {
				canonicalRoot = filepath.Clean(*desc.WorkspaceRoot)
			}
		}

		instances = append(instances, &DiscoveredInstance{
			Desc:                   desc,
			DescriptorPath:         descPath,
			CanonicalWorkspaceRoot: canonicalRoot,
			SocketInode:            inode,
		})
	}

	sort.Slice(instances, func(i, j int) bool {
		return instances[i].Desc.CoreInstanceID < instances[j].Desc.CoreInstanceID
	})

	return instances, nil
}

func unlinkDeadDescriptor(descPath string, euid uint32) error {
	var st unix.Stat_t
	if err := unix.Lstat(descPath, &st); err != nil {
		return err
	}
	if (uint32(st.Mode)&unix.S_IFMT) != unix.S_IFREG || st.Uid != euid || (uint32(st.Mode)&0o777) != 0o600 {
		return ErrInvalidDescriptor
	}
	return os.Remove(descPath)
}

func unlinkDeadSocket(socketPath string, euid uint32) error {
	if _, err := ValidateSocket(socketPath, euid); err != nil {
		return err
	}
	return os.Remove(socketPath)
}

func candidatesFrom(instances []*DiscoveredInstance) []Candidate {
	out := make([]Candidate, 0, len(instances))
	for _, inst := range instances {
		out = append(out, inst.ToCandidate())
	}
	return out
}

// SelectStartup discovers instances and selects one according to strict precedence:
// 1. Explicit --descriptor or --instance
// 2. Canonical --project or PWD match against workspace_root (when unique)
// 3. Single live instance if only one exists (only when --project was not explicitly specified)
func SelectStartup(opts SelectOptions, euid uint32) (*DiscoveredInstance, []Candidate, *SelectionError) {
	runtimeDir := ResolveRuntimeDir(opts.RuntimeDir, euid)

	if opts.DescriptorPath != "" {
		return selectExplicitDescriptor(opts, runtimeDir, euid)
	}

	all, err := Discover(runtimeDir, euid)
	if err != nil {
		return nil, nil, &SelectionError{
			Code:       "discovery_failed",
			Message:    err.Error(),
			RuntimeDir: runtimeDir,
			Candidates: []Candidate{},
		}
	}
	allCandidates := candidatesFrom(all)

	if opts.InstanceID != "" {
		for _, inst := range all {
			if inst.Desc.CoreInstanceID == opts.InstanceID {
				return inst, allCandidates, nil
			}
		}
		return nil, allCandidates, &SelectionError{
			Code:       "instance_not_found",
			Message:    fmt.Sprintf("no live Minga instance with core_instance_id %q", opts.InstanceID),
			RuntimeDir: runtimeDir,
			Candidates: allCandidates,
		}
	}

	if opts.ProjectPath != "" {
		canonicalProject, err := CanonicalPath(opts.ProjectPath)
		if err != nil {
			return nil, allCandidates, &SelectionError{
				Code:       "invalid_project",
				Message:    fmt.Sprintf("cannot resolve project path %q: %v", opts.ProjectPath, err),
				RuntimeDir: runtimeDir,
				Candidates: allCandidates,
			}
		}
		matches := filterByWorkspace(all, canonicalProject)
		if len(matches) == 1 {
			return matches[0], allCandidates, nil
		}
		if len(matches) > 1 {
			matchCandidates := candidatesFrom(matches)
			return nil, matchCandidates, &SelectionError{
				Code:       "ambiguous_instance",
				Message:    fmt.Sprintf("multiple Minga instances match project %s; pass --instance or --descriptor", canonicalProject),
				RuntimeDir: runtimeDir,
				Candidates: matchCandidates,
			}
		}
		code := "project_not_matched"
		msg := fmt.Sprintf("no live Minga instance matches project %s", canonicalProject)
		if len(all) == 0 {
			code = "no_live_instances"
			msg = "no live Minga instances found"
		}
		return nil, allCandidates, &SelectionError{
			Code:       code,
			Message:    msg,
			RuntimeDir: runtimeDir,
			Candidates: allCandidates,
		}
	}

	// Precedence 2b: PWD match when --project was not passed.
	if opts.WorkingDir != "" {
		if canonicalPWD, err := CanonicalPath(opts.WorkingDir); err == nil {
			matches := filterByWorkspace(all, canonicalPWD)
			if len(matches) == 1 {
				return matches[0], allCandidates, nil
			}
			if len(matches) > 1 {
				matchCandidates := candidatesFrom(matches)
				return nil, matchCandidates, &SelectionError{
					Code:       "ambiguous_instance",
					Message:    fmt.Sprintf("multiple Minga instances match working directory %s; pass --instance or --descriptor", canonicalPWD),
					RuntimeDir: runtimeDir,
					Candidates: matchCandidates,
				}
			}
		}
	}

	// Precedence 3: Single live instance overall.
	if len(all) == 1 {
		return all[0], allCandidates, nil
	}
	if len(all) == 0 {
		return nil, []Candidate{}, &SelectionError{
			Code:       "no_live_instances",
			Message:    "no live Minga instances found",
			RuntimeDir: runtimeDir,
			Candidates: []Candidate{},
		}
	}

	return nil, allCandidates, &SelectionError{
		Code:       "ambiguous_instance",
		Message:    "multiple Minga instances are running and none matched uniquely; pass --instance, --descriptor, or --project",
		RuntimeDir: runtimeDir,
		Candidates: allCandidates,
	}
}

func selectExplicitDescriptor(opts SelectOptions, runtimeDir string, euid uint32) (*DiscoveredInstance, []Candidate, *SelectionError) {
	all, _ := Discover(runtimeDir, euid)
	allCandidates := candidatesFrom(all)

	descPath := cleanAbs(opts.DescriptorPath)
	desc, err := ValidateAndReadDescriptor(descPath, euid, true)
	if err != nil {
		return nil, allCandidates, &SelectionError{
			Code:       "invalid_descriptor",
			Message:    err.Error(),
			RuntimeDir: runtimeDir,
			Candidates: allCandidates,
		}
	}
	if opts.InstanceID != "" && desc.CoreInstanceID != opts.InstanceID {
		return nil, allCandidates, &SelectionError{
			Code:       "instance_mismatch",
			Message:    fmt.Sprintf("descriptor core_instance_id %q does not match --instance %q", desc.CoreInstanceID, opts.InstanceID),
			RuntimeDir: runtimeDir,
			Candidates: allCandidates,
		}
	}
	inode, err := ProbeSocket(desc.Socket, euid)
	if err != nil {
		if errors.Is(err, ErrSocketMissing) {
			_ = unlinkDeadDescriptor(descPath, euid)
		} else if errors.Is(err, ErrSocketDead) {
			_ = unlinkDeadSocket(desc.Socket, euid)
			_ = unlinkDeadDescriptor(descPath, euid)
		}
		return nil, allCandidates, &SelectionError{
			Code:       "instance_unavailable",
			Message:    fmt.Sprintf("descriptor socket unavailable: %v", err),
			RuntimeDir: runtimeDir,
			Candidates: allCandidates,
		}
	}

	canonicalRoot := ""
	if desc.WorkspaceRoot != nil && *desc.WorkspaceRoot != "" {
		if c, err := CanonicalPath(*desc.WorkspaceRoot); err == nil {
			canonicalRoot = c
		} else {
			canonicalRoot = filepath.Clean(*desc.WorkspaceRoot)
		}
	}

	inst := &DiscoveredInstance{
		Desc:                   desc,
		DescriptorPath:         descPath,
		CanonicalWorkspaceRoot: canonicalRoot,
		SocketInode:            inode,
	}
	return inst, allCandidates, nil
}

func filterByWorkspace(instances []*DiscoveredInstance, canonicalRoot string) []*DiscoveredInstance {
	var matches []*DiscoveredInstance
	for _, inst := range instances {
		if inst.CanonicalWorkspaceRoot != "" && inst.CanonicalWorkspaceRoot == canonicalRoot {
			matches = append(matches, inst)
		}
	}
	return matches
}
