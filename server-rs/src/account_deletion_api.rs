use super::*;

pub(crate) async fn preview(State(st): State<AppState>, headers: HeaderMap) -> Response {
    let user = gate!(authenticated_user(&headers, &st));
    match st.workspaces.deletion_preview(&user) {
        Ok(v) => Json(v).into_response(),
        Err(e) => store_failure(e),
    }
}

pub(crate) async fn request(
    State(st): State<AppState>,
    headers: HeaderMap,
    Json(body): Json<Value>,
) -> Response {
    let user = gate!(mutation_user(&headers, &st));
    // Like sign-out/leaving a team, deletion must remain available to suspended
    // and waitlisted people. It grants no product access and starts no AI work.
    if body["confirm"] != "DELETE" || body["userId"] != user {
        return api_error(
            StatusCode::BAD_REQUEST,
            "Подтвердите удаление текущего аккаунта.",
        );
    }
    let (reply, receive) = tokio::sync::oneshot::channel();
    st.hub.send(HubCmd::RequestAccountDeletion {
        user_id: user,
        transfers: body["transfers"].clone(),
        receipt: body["receipt"].as_str().unwrap_or_default().to_string(),
        reply,
    });
    match receive.await {
        Ok(Ok(receipt)) => (
            StatusCode::ACCEPTED,
            Json(json!({"status":"pending","receipt":receipt})),
        )
            .into_response(),
        Ok(Err(e)) => refusal(StatusCode::CONFLICT, e),
        Err(_) => api_error(
            StatusCode::SERVICE_UNAVAILABLE,
            "Удаление недоступно. Повторите попытку.",
        ),
    }
}

/// `POST /api/admin/users/{user_id}/delete {confirm:"DELETE"}`: a platform
/// admin deletes another person's account. It is the SAME erasure the person
/// can request for themselves (`request` above): tombstones, sessions revoked,
/// devices revoked, hosted data erased by `reconcile`. Not available for
/// oneself, for another admin or the hub owner, or for a person who owns a
/// team with other members (ownership never moves silently).
pub(crate) async fn admin_delete(
    State(st): State<AppState>,
    headers: HeaderMap,
    AxumPath(target): AxumPath<String>,
    Json(body): Json<Value>,
) -> Response {
    let actor = gate!(admin_mutation_user(&headers, &st));
    gate!(require_active(&st, &actor));
    if body["confirm"] != "DELETE" {
        return api_error(StatusCode::BAD_REQUEST, "Подтвердите удаление.");
    }
    if target == actor {
        return api_error(
            StatusCode::BAD_REQUEST,
            "Свою учётку здесь удалить нельзя: используйте удаление аккаунта в профиле.",
        );
    }
    if target == st.bootstrap_user_id || st.platform_admins.contains(&target) {
        return (
            StatusCode::CONFLICT,
            Json(json!({"code":"privileged_account","error":"Администратора нельзя удалить: сначала снимите с него полномочия."})),
        )
            .into_response();
    }
    match st.workspaces.user_exists(&target) {
        Ok(true) => {}
        Ok(false) => return api_error(StatusCode::NOT_FOUND, "Человек не найден."),
        Err(e) => return store_failure(e),
    }
    match st.workspaces.deletion_pending(&target) {
        Ok(false) => {}
        Ok(true) => return api_error(StatusCode::CONFLICT, "Удаление уже выполняется."),
        Err(e) => return store_failure(e),
    }
    let transfers = match st.workspaces.deletion_preview(&target) {
        Ok(v) => v["transfers"].clone(),
        Err(e) => return store_failure(e),
    };
    if let Some(teams) = transfers.as_array().filter(|v| !v.is_empty()) {
        let names: Vec<&str> = teams.iter().filter_map(|v| v["name"].as_str()).collect();
        return (
            StatusCode::CONFLICT,
            Json(json!({"code":"team_has_members","teams":teams,"error":format!("Человек владеет командой с участниками ({}). Сначала передайте команду другому владельцу.", names.join(", "))})),
        )
            .into_response();
    }
    let receipt = format!("{}{}", Uuid::new_v4().simple(), Uuid::new_v4().simple());
    let (reply, receive) = tokio::sync::oneshot::channel();
    st.hub.send(HubCmd::RequestAccountDeletion {
        user_id: target.clone(),
        transfers,
        receipt: receipt.clone(),
        reply,
    });
    match receive.await {
        Ok(Ok(_)) => {}
        Ok(Err(e)) => return refusal(StatusCode::CONFLICT, e),
        Err(_) => {
            return api_error(
                StatusCode::SERVICE_UNAVAILABLE,
                "Удаление недоступно. Повторите попытку.",
            )
        }
    }
    // The erasure deletes every audit row that names the person, so the row
    // names the erasure (a receipt prefix), never the person or their address.
    if let Some(ws) = st.workspaces.audit_workspace_for(&actor) {
        let _ = st.workspaces.audit(
            &ws,
            &actor,
            "user.deleted_by_admin",
            "user",
            &format!("erasure:{}", &crate::workspace::hash_token(&receipt)[..16]),
            &json!({}),
        );
    }
    println!("[access] account deletion requested by an admin");
    st.hub.send(HubCmd::RefreshWorkspaceState);
    (StatusCode::ACCEPTED, Json(json!({"status":"pending"}))).into_response()
}

/// Random receipt in a POST body, never an account id or credential in a URL.
pub(crate) async fn status(
    State(st): State<AppState>,
    headers: HeaderMap,
    Json(body): Json<Value>,
) -> Response {
    let ip = rate_window::rate_ip(client_ip(&headers).as_deref());
    let key = match check_window_quota(
        &st,
        &format!("deletion-status:{}", ip.as_deref().unwrap_or("?")),
        60,
        60_000,
        "too many status requests",
    ) {
        Ok(key) => key,
        Err(response) => return response,
    };
    record_window_hit(&st, &key, 60_000);
    let receipt = body["receipt"].as_str().unwrap_or("");
    if receipt.len() != 64 || !receipt.bytes().all(|b| b.is_ascii_hexdigit()) {
        return api_error(StatusCode::NOT_FOUND, "receipt not found");
    }
    match st.workspaces.deletion_status(receipt) {
        Ok(Some(status)) => Json(json!({"status":status})).into_response(),
        Ok(None) => api_error(StatusCode::NOT_FOUND, "receipt not found"),
        Err(e) => store_failure(e),
    }
}

pub(crate) async fn reconcile(st: AppState) {
    loop {
        if let Ok(users) = st.workspaces.pending_deletions() {
            for user in users {
                if let Err(error) = process(&st, &user).await {
                    // No names, addresses, tokens or external response bodies.
                    eprintln!("[account-deletion] cleanup pending: {error}");
                }
            }
        }
        tokio::time::sleep(Duration::from_secs(15)).await;
    }
}

async fn process(st: &AppState, user: &str) -> Result<(), &'static str> {
    {
        let mut inflight = st
            .seat_inflight
            .lock()
            .map_err(|_| "gateway operation lock")?;
        if !inflight.insert(user.to_string()) {
            return Ok(());
        }
    }
    let result = process_exclusive(st, user).await;
    st.seat_inflight
        .lock()
        .map_err(|_| "gateway operation lock")?
        .remove(user);
    result
}

async fn process_exclusive(st: &AppState, user: &str) -> Result<(), &'static str> {
    // Wait for an already-claimed create/resume to finish, then erase its result.
    if st
        .workspaces
        .has_provisioning_in_flight(user)
        .map_err(|_| "provisioning lookup")?
    {
        return Ok(());
    }
    let access = st
        .workspaces
        .access_state(user)
        .map_err(|_| "access lookup")?;
    if st.llmgw.is_none() && access.seat_status != "none" {
        return Err("gateway configuration required to verify erasure");
    }
    if !st
        .workspaces
        .ensure_sandbox_erasure(user)
        .map_err(|_| "sandbox erasure inventory")?
    {
        return Ok(());
    }
    if let (Some(gateway), Some(email)) = (&st.llmgw, st.workspaces.seat_key(user)) {
        if gateway
            .find_seat(&email)
            .await
            .map_err(|_| "gateway lookup")?
            .is_some()
        {
            gateway
                .erase_seat(&email)
                .await
                .map_err(|_| "gateway revocation")?;
        }
    }
    if !st
        .workspaces
        .apple_tokens(user)
        .map_err(|_| "Apple identity lookup")?
        .is_empty()
    {
        st.apple_auth
            .as_ref()
            .ok_or("Apple configuration required for revocation")?
            .revoke_account(&st.workspaces, user)
            .await?;
    }
    // The cloud browser keeps the person's live logins outside the hub's DB.
    crate::browser::erase_owner(st, user).await?;
    let (reply, receive) = tokio::sync::oneshot::channel();
    st.hub.send(HubCmd::EraseAccount {
        user_id: user.to_string(),
        reply,
    });
    receive
        .await
        .map_err(|_| "hub unavailable")?
        .map_err(|_| "database erasure")
}
