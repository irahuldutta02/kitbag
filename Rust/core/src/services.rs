//! Databases run in Docker, each from its own compose file.

use std::{collections::HashMap, fs, path::Path};

use crate::{
    files::{failed, write_whole},
    png_palette::FileError,
    shell::{CommandInput, CommandResult, Listener, first_program, home, run, say, stream},
};

/// Development-only credentials (admin/admin); ports are only published to this Mac.
#[derive(uniffi::Record)]
pub struct ServiceRecipe {
    pub id: String,
    pub container: String,
    /// Other containers in the compose file, run along with it.
    pub companions: Vec<String>,
    /// The data volume's name inside the compose file.
    pub volume: String,
    pub compose: String,
}

impl ServiceRecipe {
    /// Companions first, so they are stopped first.
    fn containers(&self) -> impl Iterator<Item = &str> {
        self.companions.iter().chain([&self.container]).map(String::as_str)
    }
}

#[uniffi::export]
pub fn service_recipe(id: String) -> Option<ServiceRecipe> {
    let (container, companions, volume, compose): (_, &[&str], _, _) = match id.as_str() {
        "mongo" => ("mongo-db", &[], "mongo_data", include_str!("services/mongo.yml")),
        "postgres" => ("postgres-db", &[], "postgres_data", include_str!("services/postgres.yml")),
        "valkey" => ("valkey-db", &["valkey-admin"], "valkey_data", include_str!("services/valkey.yml")),
        _ => return None,
    };
    Some(ServiceRecipe {
        id,
        container: container.into(),
        companions: companions.iter().map(|&c| c.into()).collect(),
        volume: volume.into(),
        compose: compose.into(),
    })
}

#[derive(Debug, Default, uniffi::Record)]
pub struct DockerStatus {
    pub installed: bool,
    /// Every container, and whether it runs. `None` when the engine doesn't answer.
    pub containers: Option<HashMap<String, bool>>,
}

/// Docker needs its own folder in the PATH: credential helpers live there.
fn environment() -> HashMap<String, String> {
    let path = "/Applications/Docker.app/Contents/Resources/bin:/usr/local/bin:/opt/homebrew/bin:/usr/bin:/bin";
    HashMap::from([("PATH".into(), path.into())])
}

fn program() -> Option<String> {
    first_program([
        "/usr/local/bin/docker",
        "/opt/homebrew/bin/docker",
        "/Applications/Docker.app/Contents/Resources/bin/docker",
    ])
}

/// The engine answering is the truth for "Docker is on"; its app running isn't enough.
#[uniffi::export]
pub fn docker_status() -> DockerStatus {
    let home = home();
    let installed = Path::new("/Applications/Docker.app").exists() || home.join("Applications/Docker.app").exists();
    let socket = home.join(".docker/run/docker.sock").exists() || Path::new("/var/run/docker.sock").exists();
    let answer = || {
        let r = run(&program()?, &["ps", "-a", "--format", "{{.Names}} {{.State}}"], &environment(), 30.0)?;
        r.ok().then(|| read_containers(&r.output))
    };
    DockerStatus { installed, containers: (installed && socket).then(answer).flatten() }
}

fn read_containers(output: &str) -> HashMap<String, bool> {
    output.lines().filter_map(|l| l.split_once(' ')).map(|(name, state)| (name.into(), state.trim() == "running")).collect()
}

/// Runs `docker` with these arguments, showing what it does. An error holds its last words.
#[uniffi::export]
pub fn run_docker(args: Vec<String>, listener: Listener) -> Result<(), FileError> {
    let args: Vec<&str> = args.iter().map(String::as_str).collect();
    docker(&args, &listener)
}

fn docker(args: &[&str], listener: &Listener) -> Result<(), FileError> {
    let program = program().ok_or_else(|| failed("Docker isn't installed. Install it in Settings."))?;
    say(listener, format!("$ docker {}\n", args.join(" ")));
    match stream(&program, args, &environment(), CommandInput::Nothing, None, listener) {
        Some(CommandResult { status: 0, .. }) => Ok(()),
        Some(r) => Err(failed(r.output.lines().rfind(|l| !l.is_empty()).unwrap_or("Docker couldn't do that."))),
        None => Err(failed("Couldn't run Docker.")),
    }
}

#[derive(Clone, Copy, PartialEq, uniffi::Enum)]
pub enum ServiceAction {
    /// Makes the container without starting it.
    Install,
    Start,
    Stop,
    Remove { with_data: bool },
}

/// Needs the engine to be running. The compose file goes in `folder`.
#[uniffi::export]
pub fn run_service(id: String, action: ServiceAction, folder: String, listener: Listener) -> Result<(), FileError> {
    let service = service_recipe(id).ok_or_else(|| failed("That service doesn't exist."))?;
    let containers = docker_status().containers.unwrap_or_default();
    let existing: Vec<&str> = service.containers().filter(|c| containers.contains_key(*c)).collect();
    let on_existing = |command: &[&str]| {
        if existing.is_empty() { Ok(()) } else { docker(&[command, &existing].concat(), &listener) }
    };
    let project = format!("kitbag-{}", service.id);
    let compose = |command: &[&str]| {
        let folder = Path::new(&folder).join(&service.id);
        fs::create_dir_all(&folder).map_err(failed)?;
        let file = folder.join("docker-compose.yml");
        write_whole(&file, service.compose.as_bytes(), None).map_err(failed)?;
        docker(&[&["compose", "-p", &project, "-f", &file.to_string_lossy()], command].concat(), &listener)
    };
    match action {
        ServiceAction::Install if containers.contains_key(&service.container) => Ok(()),
        ServiceAction::Install => compose(&["create"]),
        ServiceAction::Stop => on_existing(&["stop"]),
        ServiceAction::Start => {
            // `up` starts companions in order and adds any that an older install doesn't have yet.
            let up = || compose(&["up", "-d"]);
            let simple = service.companions.is_empty() && !existing.is_empty();
            let started = if simple { docker(&["start", &service.container], &listener) } else { up() };
            // A container with broken storage, or a leftover one with the same name, can't start:
            // make it anew. The data volume stays.
            started.or_else(|_| {
                say(&listener, format!("Start failed; recreating {}…\n", service.container));
                let all: Vec<&str> = service.containers().collect();
                let _ = docker(&[&["rm", "-f"], &all[..]].concat(), &listener);
                up()
            })
        }
        ServiceAction::Remove { with_data } => {
            on_existing(&["rm", "-f"])?;
            // Compose names the volume <project>_<volume>.
            if with_data { docker(&["volume", "rm", &format!("{project}_{}", service.volume)], &listener) } else { Ok(()) }
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn recipes_match_their_compose_files() {
        for id in ["mongo", "postgres", "valkey"] {
            let s = service_recipe(id.into()).unwrap();
            // Removing deletes this volume by name.
            assert!(s.compose.contains(&format!("- {}:/", s.volume)));
            for c in s.containers() {
                assert!(s.compose.contains(&format!("container_name: {c}")));
            }
            // Nothing is reachable from other computers.
            assert!(s.compose.lines().filter(|l| l.trim().starts_with("- \"") && l.contains(':')).all(|l| l.contains("127.0.0.1:")));
        }
        assert!(service_recipe("x".into()).is_none());
    }

    #[test]
    fn reads_container_states() {
        let all = read_containers("mongo-db running\nold exited\n");
        assert_eq!(all, HashMap::from([("mongo-db".into(), true), ("old".into(), false)]));
    }
}
