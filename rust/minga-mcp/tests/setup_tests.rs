#![forbid(unsafe_code)]

mod common;

use std::fs;
use std::os::unix::fs::PermissionsExt;
use std::path::PathBuf;
use std::sync::{Arc, Mutex};

use minga_mcp::discovery::Descriptor;
use minga_mcp::setup::{
    CmdOutput, DoctorOptions, SetupOptions, apply_json_merge, check_json_registered,
    lookup_path_with_fallback, real_stat, resolve_minga_binary, run_doctor, run_setup,
};
use serde_json::Value;

use common::{
    TempDir, base_test_deps, bind_unix_listener, make_executable, make_short_socket_path,
    write_descriptor_file,
};

#[test]
fn test_resolve_minga_binary_layouts() {
    let root = TempDir::new("mmcp-resolve");

    // 1. Bundled Minga.app sibling: Contents/Resources/bin/minga-mcp -> Contents/Resources/bin/minga
    let app_bin_dir = root.path().join("Minga.app/Contents/Resources/bin");
    let app_minga = make_executable(&app_bin_dir.join("minga"));
    let app_mcp = make_executable(&app_bin_dir.join("minga-mcp"));
    let mut deps = base_test_deps(root.path(), root.path());
    let app_mcp_clone = app_mcp.clone();
    deps.executable = Box::new(move || Ok(app_mcp_clone.clone()));
    let got = resolve_minga_binary("", &deps).expect("app sibling");
    assert_eq!(got, app_minga);

    // 2. Bundled Minga.app release priv: Contents/Resources/release/lib/minga-0.1.0/priv/minga-mcp -> Contents/Resources/bin/minga
    let priv_mcp = make_executable(
        &root
            .path()
            .join("Minga.app/Contents/Resources/release/lib/minga-0.1.0/priv/minga-mcp"),
    );
    deps.executable = Box::new(move || Ok(priv_mcp.clone()));
    let got = resolve_minga_binary("", &deps).expect("app priv");
    assert_eq!(got, app_minga);

    // 3. Source checkout: priv/minga-mcp -> bin/minga
    let checkout = root.path().join("checkout");
    let checkout_minga = make_executable(&checkout.join("bin/minga"));
    let checkout_mcp = make_executable(&checkout.join("priv/minga-mcp"));
    deps.executable = Box::new(move || Ok(checkout_mcp.clone()));
    let got = resolve_minga_binary("", &deps).expect("checkout");
    assert_eq!(got, checkout_minga);

    // 4. PATH fallback
    let path_minga = make_executable(&root.path().join("pathbin/minga"));
    let path_minga_clone = path_minga.clone();
    deps.executable = Box::new(|| Ok("/nonexistent/minga-mcp".to_string()));
    deps.lookup_path = Box::new(move |file| {
        if file == "minga" {
            Ok(path_minga_clone.clone())
        } else {
            Err("not found".to_string())
        }
    });
    let got = resolve_minga_binary("", &deps).expect("PATH fallback");
    assert_eq!(got, path_minga);

    // 5. MINGA_BIN env override wins over PATH and Executable
    let env_minga = make_executable(&root.path().join("override/minga"));
    let env_minga_clone = env_minga.clone();
    deps.getenv = Box::new(move |k| {
        if k == "MINGA_BIN" {
            env_minga_clone.clone()
        } else {
            String::new()
        }
    });
    let got = resolve_minga_binary("", &deps).expect("MINGA_BIN");
    assert_eq!(got, env_minga);

    // 6. Explicit --minga-bin override wins over MINGA_BIN
    let cli_minga = make_executable(&root.path().join("cli/minga"));
    let got = resolve_minga_binary(&cli_minga, &deps).expect("cli override");
    assert_eq!(got, cli_minga);

    // 7. Missing binary returns clear error
    let missing_deps = base_test_deps(root.path(), root.path());
    assert!(resolve_minga_binary("", &missing_deps).is_err());
}

#[test]
fn test_setup_dry_run_makes_zero_filesystem_writes() {
    let root = TempDir::new("mmcp-dryrun");
    let home = root.path().join("home");
    let project = root.path().join("proj");
    fs::create_dir_all(&home).expect("mkdir home");
    fs::create_dir_all(&project).expect("mkdir proj");
    let minga_bin = make_executable(&root.path().join("bin/minga"));

    let mut deps = base_test_deps(&home, &project);
    deps.lookup_path = Box::new(|file| match file {
        "claude" | "codex" | "omp" => Ok(format!("/usr/local/bin/{file}")),
        _ => Err("not found".to_string()),
    });

    let report = run_setup(
        &SetupOptions {
            apply: false,
            minga_bin: minga_bin.clone(),
            ..SetupOptions::default()
        },
        &deps,
    )
    .expect("RunSetup dry-run");
    assert!(report.ok);
    assert!(!report.applied);
    assert_eq!(report.minga_bin, minga_bin);

    for p in [
        home.join(".claude.json"),
        home.join(".codex"),
        home.join(".omp"),
        home.join(".cursor"),
        project.join(".mcp.json"),
        project.join(".omp"),
        project.join(".cursor"),
    ] {
        assert!(
            !p.exists(),
            "dry-run created unexpected path: {}",
            p.display()
        );
    }

    let find = |id: &str| report.harnesses.iter().find(|h| h.id == id).unwrap();
    assert!(find("claude").detected);
    assert!(find("codex").detected);
    assert!(find("omp").detected);
    assert!(!find("pi").detected);
    assert!(!find("cursor").detected);
    assert!(find("claude").command.contains(&minga_bin));
    assert!(find("omp").snippet.is_some());
}

#[test]
fn test_atomic_json_merge_for_omp_cursor_and_dot_mcp() {
    let root = TempDir::new("mmcp-jsonmerge");
    let home = root.path().join("home");
    let project = root.path().join("proj");
    fs::create_dir_all(&home).expect("mkdir home");
    fs::create_dir_all(&project).expect("mkdir proj");
    let minga_bin = make_executable(&root.path().join("bin/minga"));
    let deps = base_test_deps(&home, &project);

    // 1. Fresh omp user config: creates ~/.omp/agent/mcp.json with safe perms.
    let report = run_setup(
        &SetupOptions {
            targets: vec!["omp".to_string()],
            scope: "user".to_string(),
            apply: true,
            minga_bin: minga_bin.clone(),
            ..SetupOptions::default()
        },
        &deps,
    )
    .expect("omp apply");
    assert!(report.ok);
    assert_eq!(report.harnesses.len(), 1);
    assert_eq!(report.harnesses[0].status, "configured");

    let omp_path = home.join(".omp/agent/mcp.json");
    let meta = fs::metadata(&omp_path).expect("omp mcp.json exists");
    assert_eq!(meta.permissions().mode() & 0o777, 0o600);

    // 2. Existing cursor config with other servers + top-level keys + 0o640 perms.
    let cursor_path = home.join(".cursor/mcp.json");
    fs::create_dir_all(cursor_path.parent().unwrap()).expect("mkdir .cursor");
    let existing =
        r#"{"theme":"dark","mcpServers":{"github":{"command":"npx","args":["-y","gh"]}}}"#;
    fs::write(&cursor_path, existing).expect("write cursor");
    fs::set_permissions(&cursor_path, fs::Permissions::from_mode(0o640)).expect("chmod 0640");

    let report = run_setup(
        &SetupOptions {
            targets: vec!["cursor".to_string()],
            scope: "user".to_string(),
            apply: true,
            minga_bin: minga_bin.clone(),
            ..SetupOptions::default()
        },
        &deps,
    )
    .expect("cursor apply");
    assert!(report.ok);

    let parsed: Value = serde_json::from_slice(&fs::read(&cursor_path).unwrap()).unwrap();
    assert_eq!(parsed["theme"], "dark");
    assert!(parsed["mcpServers"]["github"].is_object());
    assert_eq!(parsed["mcpServers"]["minga"]["command"], minga_bin);
    let cursor_meta = fs::metadata(&cursor_path).unwrap();
    assert_eq!(cursor_meta.permissions().mode() & 0o777, 0o640);

    // 3. Project .mcp.json (`json` target defaults to project scope).
    let report = run_setup(
        &SetupOptions {
            targets: vec!["json".to_string()],
            apply: true,
            minga_bin: minga_bin.clone(),
            ..SetupOptions::default()
        },
        &deps,
    )
    .expect("json apply");
    assert!(report.ok);
    let dot_mcp = project.join(".mcp.json");
    assert!(check_json_registered(&dot_mcp.to_string_lossy()));

    // 4. Malformed JSON is rejected without clobbering.
    let malformed = "{not valid json";
    fs::write(&dot_mcp, malformed).expect("write malformed");
    let report = run_setup(
        &SetupOptions {
            targets: vec!["json".to_string()],
            apply: true,
            minga_bin,
            ..SetupOptions::default()
        },
        &deps,
    )
    .expect("top-level ok with per-harness failure");
    assert!(!report.ok);
    assert_eq!(report.harnesses[0].status, "failed");
    assert!(report.harnesses[0].error.contains("malformed JSON"));
    assert_eq!(fs::read_to_string(&dot_mcp).unwrap(), malformed);
}

#[test]
fn test_cli_harnesses_invocation_and_missing_cli_error() {
    let root = TempDir::new("mmcp-cliharness");
    let home = root.path().join("home");
    let project = root.path().join("proj");
    fs::create_dir_all(&home).expect("mkdir home");
    fs::create_dir_all(&project).expect("mkdir proj");
    let minga_bin = make_executable(&root.path().join("bin/minga"));

    // 1. Missing CLI returns clear error and does not invoke RunCmd.
    let mut deps = base_test_deps(&home, &project);
    let report = run_setup(
        &SetupOptions {
            targets: vec!["claude".into(), "codex".into(), "pi".into()],
            apply: true,
            minga_bin: minga_bin.clone(),
            ..SetupOptions::default()
        },
        &deps,
    )
    .expect("run_setup");
    assert!(!report.ok);
    for h in &report.harnesses {
        assert_eq!(h.status, "failed");
        assert!(h.error.contains("not found on PATH"));
    }

    // 2. When CLIs are on PATH, verify exact commands and working directories.
    #[derive(Clone, Debug, PartialEq, Eq)]
    struct Call {
        dir: String,
        name: String,
        args: Vec<String>,
    }
    let calls: Arc<Mutex<Vec<Call>>> = Arc::new(Mutex::new(Vec::new()));
    let calls_ref = Arc::clone(&calls);

    deps.lookup_path = Box::new(|file| Ok(format!("/mock/bin/{file}")));
    deps.run_cmd = Box::new(move |dir, name, args| {
        calls_ref.lock().unwrap().push(Call {
            dir: dir.to_string(),
            name: name.to_string(),
            args: args.to_vec(),
        });
        CmdOutput {
            output: b"ok".to_vec(),
            error: None,
        }
    });

    let report = run_setup(
        &SetupOptions {
            targets: vec!["claude".into(), "codex".into(), "pi".into()],
            scope: "user".to_string(),
            explicit_scope: true,
            apply: true,
            minga_bin: minga_bin.clone(),
            ..SetupOptions::default()
        },
        &deps,
    )
    .expect("user CLI apply");
    assert!(report.ok);

    let expected_user = vec![
        Call {
            dir: String::new(),
            name: "/mock/bin/claude".to_string(),
            args: vec![
                "mcp", "add", "--scope", "user", "minga", "--", &minga_bin, "mcp",
            ]
            .into_iter()
            .map(str::to_string)
            .collect(),
        },
        Call {
            dir: String::new(),
            name: "/mock/bin/codex".to_string(),
            args: vec!["mcp", "add", "minga", "--", &minga_bin, "mcp"]
                .into_iter()
                .map(str::to_string)
                .collect(),
        },
        Call {
            dir: String::new(),
            name: "/mock/bin/pi".to_string(),
            args: vec![
                "mcp", "add", "--scope", "user", "minga", "--", &minga_bin, "mcp",
            ]
            .into_iter()
            .map(str::to_string)
            .collect(),
        },
    ];
    assert_eq!(*calls.lock().unwrap(), expected_user);

    // 3. Project scope passes project dir for claude & pi, rejects explicit codex project scope.
    calls.lock().unwrap().clear();
    let report = run_setup(
        &SetupOptions {
            targets: vec!["claude".into(), "pi".into(), "codex".into()],
            scope: "project".to_string(),
            explicit_scope: true,
            apply: true,
            minga_bin: minga_bin.clone(),
            ..SetupOptions::default()
        },
        &deps,
    )
    .expect("project CLI apply");
    assert!(!report.ok);

    let recorded = calls.lock().unwrap();
    assert_eq!(recorded.len(), 2);
    let canon_proj = fs::canonicalize(&project).unwrap();
    let expected_proj = canon_proj.to_string_lossy();
    assert_eq!(recorded[0].dir, expected_proj);
    assert_eq!(
        recorded[0].args,
        vec![
            "mcp", "add", "--scope", "project", "minga", "--", &minga_bin, "mcp"
        ]
    );
    assert_eq!(recorded[1].dir, expected_proj);
    assert_eq!(
        recorded[1].args,
        vec![
            "mcp", "add", "--scope", "project", "minga", "--", &minga_bin, "mcp"
        ]
    );
}

#[test]
fn test_doctor_inspects_config_instances_and_harnesses() {
    let root = TempDir::new("mmcp-doc");
    let home = root.path().join("home");
    let project = root.path().join("proj");
    let runtime_dir = root.path().join("rt");
    for d in [
        home.join(".config/minga"),
        home.join(".codex"),
        home.join(".omp/agent"),
        project.clone(),
        runtime_dir.clone(),
    ] {
        fs::create_dir_all(&d).expect("mkdir");
        fs::set_permissions(&d, fs::Permissions::from_mode(0o700)).expect("chmod");
    }
    let minga_bin = make_executable(&root.path().join("bin/minga"));

    let cfg_path = home.join(".config/minga/config.exs");
    fs::write(
        &cfg_path,
        "# set :mcp_server, :off\nuse Minga.Config\nset :mcp_server, :sessions\n",
    )
    .expect("write config.exs");

    fs::write(
        home.join(".claude.json"),
        format!(r#"{{"mcpServers":{{"minga":{{"command":"{minga_bin}","args":["mcp"]}}}}}}"#),
    )
    .unwrap();
    fs::write(
        home.join(".codex/config.toml"),
        format!("[mcp_servers.minga]\ncommand = \"{minga_bin}\"\n"),
    )
    .unwrap();
    fs::write(
        home.join(".omp/agent/mcp.json"),
        r#"{"mcpServers":{"other":{}}}"#,
    )
    .unwrap();

    let (sock_path, _sock_guard) = make_short_socket_path(&runtime_dir, "inst-1");
    let _ln = bind_unix_listener(&sock_path);

    let proj_str = project.to_string_lossy().into_owned();
    write_descriptor_file(
        &runtime_dir.join("inst-1.json"),
        &Descriptor {
            version: 1,
            core_instance_id: "inst-1".to_string(),
            socket: sock_path.to_string_lossy().into_owned(),
            token: "super-secret-token".to_string(),
            mode: "sessions".to_string(),
            workspace_root: Some(proj_str.clone()),
            pid: i64::from(std::process::id()),
            platform: "macos".to_string(),
        },
        0o600,
    );

    let mut deps = base_test_deps(&home, &project);
    deps.lookup_path = Box::new(|file| {
        if file == "claude" {
            Ok("/usr/local/bin/claude".to_string())
        } else {
            Err("not found".to_string())
        }
    });

    let doc = run_doctor(
        &DoctorOptions {
            project_dir: proj_str,
            runtime_dir: runtime_dir.to_string_lossy().into_owned(),
            minga_bin,
            config_path: String::new(),
        },
        &deps,
    )
    .expect("run_doctor");

    assert!(doc.ok, "unexpected warnings: {:?}", doc.warnings);
    assert!(doc.config.enabled);
    assert_eq!(doc.config.mcp_server, "sessions");
    assert_eq!(doc.config.source, "config.exs");
    assert_eq!(doc.instances.len(), 1);
    assert_eq!(doc.instances[0].core_instance_id, "inst-1");
    assert_eq!(doc.instances[0].mode, "sessions");

    let doc_json = serde_json::to_string(&doc).unwrap();
    assert!(!doc_json.contains("super-secret-token"));

    let find = |id: &str| doc.harnesses.iter().find(|h| h.id == id).unwrap();
    assert!(find("claude").registered);
    assert!(find("codex").registered);
    assert!(!find("omp").registered);
    assert!(find("omp").detected);
}

#[test]
fn test_antigravity_setup_user_and_project_scopes() {
    let root = TempDir::new("mmcp-agy");
    let home = root.path().join("home");
    let project = root.path().join("proj");
    fs::create_dir_all(&home).unwrap();
    fs::create_dir_all(&project).unwrap();

    let agy_dir = home.join(".gemini/antigravity");
    fs::create_dir_all(&agy_dir).unwrap();
    let user_config = home.join(".gemini/config/mcp_config.json");
    fs::create_dir_all(user_config.parent().unwrap()).unwrap();
    // 0-byte empty file on disk
    fs::write(&user_config, b"").unwrap();

    let minga_bin = make_executable(&home.join("bin/minga"));
    let deps = base_test_deps(&home, &project);

    let dry_run = run_setup(
        &SetupOptions {
            targets: vec!["antigravity".to_string()],
            scope: "user".to_string(),
            apply: false,
            project_dir: project.to_string_lossy().into_owned(),
            minga_bin: minga_bin.clone(),
            ..SetupOptions::default()
        },
        &deps,
    )
    .expect("dry_run");
    assert_eq!(dry_run.harnesses.len(), 1);
    assert!(dry_run.harnesses[0].detected);
    assert!(!dry_run.harnesses[0].registered);
    assert_eq!(dry_run.harnesses[0].target, user_config.to_string_lossy());

    let applied = run_setup(
        &SetupOptions {
            targets: vec!["antigravity".to_string()],
            scope: "user".to_string(),
            apply: true,
            project_dir: project.to_string_lossy().into_owned(),
            minga_bin: minga_bin.clone(),
            ..SetupOptions::default()
        },
        &deps,
    )
    .expect("apply user");
    assert!(applied.ok);
    assert_eq!(applied.harnesses[0].status, "configured");
    assert!(applied.harnesses[0].registered);

    let applied_proj = run_setup(
        &SetupOptions {
            targets: vec!["antigravity".to_string()],
            scope: "project".to_string(),
            apply: true,
            project_dir: project.to_string_lossy().into_owned(),
            minga_bin,
            ..SetupOptions::default()
        },
        &deps,
    )
    .expect("apply project");
    let canon_proj = fs::canonicalize(&project).unwrap();
    let proj_config = canon_proj.join(".agents/mcp_config.json");
    assert_eq!(
        applied_proj.harnesses[0].target,
        proj_config.to_string_lossy()
    );
    assert!(applied_proj.harnesses[0].registered);
    assert!(check_json_registered(&user_config.to_string_lossy()));
    assert!(check_json_registered(&proj_config.to_string_lossy()));
}

#[test]
fn test_apply_json_merge_empty_and_invalid_files() {
    let dir = TempDir::new("mmcp-emptyjson");
    let empty_path = dir.path().join("empty.json");
    fs::write(&empty_path, b"   \n").unwrap();
    apply_json_merge(&empty_path.to_string_lossy(), "/usr/local/bin/minga", 0o700)
        .expect("empty JSON file should merge cleanly");
    assert!(check_json_registered(&empty_path.to_string_lossy()));

    let bad_path = dir.path().join("bad.json");
    fs::write(&bad_path, b"{not json").unwrap();
    assert!(apply_json_merge(&bad_path.to_string_lossy(), "/usr/local/bin/minga", 0o700).is_err());
}

#[test]
fn test_lookup_path_with_fallback_finds_user_tool_dirs() {
    let home = TempDir::new("mmcp-lookup");
    let local_bin = home.path().join(".local/bin");
    fs::create_dir_all(&local_bin).unwrap();
    let fake_claude = make_executable(&local_bin.join("claude"));

    let home_str = home.path().to_string_lossy().into_owned();
    let found = lookup_path_with_fallback(
        "claude",
        &|_| Err("not found".to_string()),
        &|| Ok(home_str.clone()),
        &real_stat,
    )
    .expect("fallback lookup");
    assert_eq!(PathBuf::from(found), PathBuf::from(fake_claude));
}
