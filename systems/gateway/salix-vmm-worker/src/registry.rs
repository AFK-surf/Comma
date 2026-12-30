//! `PersonalMeshRegistryService` is retired; the worker returns `Unimplemented`
//! directly without forwarding to Salix control.

use crate::{
    gateway::Gateway,
    rpc::ServerCall,
    status::{Code, Status},
};
use std::sync::Arc;

const SERVICE: &str = "/agentvmm.trust.v1.PersonalMeshRegistryService/";

const RETIRED_METHODS: &[&str] = &[
    "CreateMesh",
    "CommitJoin",
    "CommitRevoke",
    "GetSnapshot",
    "PublishEndpoint",
    "ListEndpoints",
];

/// Whether `path` names a retired PersonalMesh registry method.
pub fn serves(path: &str) -> bool {
    path.strip_prefix(SERVICE)
        .is_some_and(|name| RETIRED_METHODS.contains(&name))
}

pub async fn serve(_gateway: Arc<Gateway>, call: ServerCall) {
    let _ = call
        .tx
        .finish(&Status::new(
            Code::Unimplemented,
            "personal mesh registry is retired",
        ))
        .await;
}
