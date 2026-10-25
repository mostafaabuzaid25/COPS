#!/usr/bin/env Rscript
# Canonical synthetic profiles/archive for real conditional drawer verification.
args <- commandArgs(trailingOnly=TRUE)
stopifnot(length(args)==1L,identical(Sys.getenv("COPS_DEV_INSTANCE"),"1"))
work <- normalizePath(args[[1L]],mustWork=TRUE)
stopifnot(startsWith(work,"/tmp/cops-ui-verify."))
source("R/site.R");source("R/utils.R");source("R/startup_guard.R");cops_fixture_guard()
for(key in c("COPS_AGENT_REGISTRY","COPS_RACKS","COPS_COLLECTION_DIR","COPS_AUTH_DB",
             "COPS_AUTH_RUNTIME_DB","COPS_RETIRED_ASSETS_DIR","COPS_CLUSTERS_CONFIG"))
  stopifnot(startsWith(normalizePath(Sys.getenv(key),mustWork=FALSE),paste0(work,"/")))
suppressPackageStartupMessages(library(shiny));source("R/app_sources.R")
snapshot_path <- file.path(Sys.getenv("COPS_COLLECTION_DIR"),"merged/all.rds")
before <- readRDS(snapshot_path)
con <- cops_registry_db();old <- DBI::dbGetQuery(con,
  "SELECT asset_id,rack,ru,height FROM rack_placements ORDER BY asset_id")
defs <- list(
  list(name="mcp-head01",profile="cluster-head",tab="Cluster",ru=40L,cluster="ui-test"),
  list(name="mcp-controller01",profile="controller",tab="Cluster",ru=36L,cluster="ui-test"),
  list(name="mcp-login01",profile="cluster-login",tab="Activity",ru=32L,cluster="ui-test"),
  list(name="mcp-group01",profile="storage",tab="Group",ru=28L,cluster="conditional-hardware"),
  list(name="mcp-retired01",profile="cpu",tab="Retirement",ru=24L,cluster="ui-test"))
now <- format(Sys.time(),"%Y-%m-%dT%H:%M:%SZ",tz="UTC")
for(d in defs){
  stopifnot(identical(cops_profile_normalize(d$profile),d$profile))
  stopifnot(is.null(cops_registry_get_asset(paste0("as-",d$name),con)))
  cops_registry_upsert_asset(list(asset_id=paste0("as-",d$name),agent_id=paste0("agent-",d$name),
    canonical_hostname=d$name,os_hostname=d$name,inventory_name=d$name,
    fqdn=paste0(d$name,".ui.test"),ssh_host="127.0.0.1",profile=d$profile,
    detected_profile=d$profile,profile_mode="auto",asset_kind="server",cluster=d$cluster,
    lifecycle_state="discovered",status="healthy",last_seen=now,
    agent_version="1.2.0",installed_version="1.2.0",
    routes_json=jsonlite::toJSON(list(agent="127.0.0.1"),auto_unbox=TRUE)),con)
  cops_registry_add_alias(paste0("as-",d$name),d$name,"fixture","authoritative",con)
}
cops_registry_close(con)
result <- cops_inventory_mutate(Sys.getenv("COPS_RACKS"),function(frame){
  for(d in defs){
    row <- stats::setNames(as.list(rep("",length(COPS_INVENTORY_FILE_COLUMNS))),COPS_INVENTORY_FILE_COLUMNS)
    row$hostname <- d$name;row$rack <- "MC-COND";row$ru <- as.character(d$ru)
    row$height <- "2";row$profile <- d$profile
    found <- which(frame$hostname==d$name)
    if(length(found)){
      stopifnot(length(found)==1L)
      frame[found,COPS_INVENTORY_FILE_COLUMNS] <- as.data.frame(row,stringsAsFactors=FALSE)
    }else frame <- rbind(frame,as.data.frame(row,stringsAsFactors=FALSE))
  }
  row <- stats::setNames(as.list(rep("",length(COPS_INVENTORY_FILE_COLUMNS))),COPS_INVENTORY_FILE_COLUMNS)
  row$rack <- "MC-COND";row$ru <- "42";row$height <- "42"
  rbind(frame,as.data.frame(row,stringsAsFactors=FALSE))
},actor="fixture-conditional",op="seed_conditional_drawers",create_infra=FALSE)
if(!isTRUE(result$ok))print(result)
stopifnot(isTRUE(result$ok))
cfg <- cops_load_clusters();cfg$clusters[[length(cfg$clusters)+1L]] <- list(
  name="conditional-hardware",public_name="Fixture storage hardware group",kind="none",
  color="#6554C0",nodes=list("mcp-group01"))
jsonlite::write_json(cfg,Sys.getenv("COPS_CLUSTERS_CONFIG"),auto_unbox=TRUE,pretty=TRUE)
nodes <- lapply(defs,function(d)list(node=d$name,hostname=d$name,profile=d$profile,
  cluster=d$cluster,power="on",collected_at=now,location=list(rack="MC-COND",rack_unit=d$ru),
  hardware=list(manufacturer="Fixture Hardware",model="PowerEdge R740",
    serial=paste0("FIXTURE-",d$name),kernel="fixture-kernel",bios_version="fixture-1.0"),
  inventory=list(source="agent",system=list(manufacturer="Fixture Hardware",product_name="PowerEdge R740"),
    processors=list(list(socket="CPU1",model="Fixture Xeon",physical_cores=16L,threads=32L,
      max_mhz=3200,current_mhz=2400)),memory=list(list(locator="DIMM_A1",size=32768,
      speed=3200,type="DDR4",populated=TRUE))),
  os=list(cpu_pct=list(value=0,status="ok",unit="%",source="agent")),
  bmc=list(power_state="on",status="ok"),ssh=list(status="reachable",state="collected"),
  sources=list(ssh=list(state="collected",collected_at=now)),
  slurm=list(status="ok",state="IDLE",state_base="IDLE",active_jobs=0L,
    state_flags=list(),partitions=list("fixture-main"),collected_at=now),
  health=list(state="HEALTHY"),gpu=list(status="not_applicable")))
names(nodes) <- vapply(defs,function(d)d$name,"")
archived <- nodes[["mcp-retired01"]]
archived$power <- "off";archived$bmc$power_state <- "off"
archived$sel <- list(status="ok",entries=1L,source="agent",source_type="agent",
  transport="local_ipmi",source_label="AGENT",collected_at=now,
  events=list(list(id="fixture-sel-001",timestamp="2026-10-01 08:30:00",
    severity="Critical",sensor="CPU1 Temperature",
    description="Fixture archived upper critical temperature event")))
retired <- cops_retire_asset("mcp-retired01",Sys.getenv("COPS_RACKS"),archived,
  actor="root",reason="Synthetic lifecycle archive verification")
stopifnot(isTRUE(retired$ok))
snapshot <- before
for(name in setdiff(names(nodes),"mcp-retired01"))snapshot$nodes[[name]] <- nodes[[name]]
snapshot$generation_id <- "gen-mcp-conditional-0001";snapshot$generated_at <- now
snapshot$meta$generation_id <- snapshot$generation_id;snapshot$meta$generated_at <- now
snapshot$meta$node_count <- length(snapshot$nodes)
merged <- dirname(snapshot_path);j <- tempfile(tmpdir=merged);r <- tempfile(tmpdir=merged);g <- tempfile(tmpdir=merged)
jsonlite::write_json(snapshot,j,auto_unbox=TRUE,digits=NA,null="null");saveRDS(snapshot,r)
jsonlite::write_json(snapshot[c("generation_id","generated_at","meta")],g,auto_unbox=TRUE)
stopifnot(file.rename(j,file.path(merged,"all.json")),file.rename(r,snapshot_path),
          file.rename(g,file.path(merged,"generation.json")))
con <- cops_registry_db();after <- DBI::dbGetQuery(con,
  "SELECT asset_id,rack,ru,height FROM rack_placements ORDER BY asset_id")
same <- after[match(old$asset_id,after$asset_id),,drop=FALSE];rownames(old)<-NULL;rownames(same)<-NULL
stopifnot(identical(old,same),!any(after$asset_id=="as-mcp-retired01"))
cops_registry_close(con)
stopifnot(all(vapply(names(before$nodes),function(n)identical(before$nodes[[n]],snapshot$nodes[[n]]),logical(1))))
truth <- lapply(defs,function(d){
  retired_flag <- identical(d$name,"mcp-retired01")
  node <- if(retired_flag)cops_retired_node(retired$record)else nodes[[d$name]]
  list(name=d$name,profile=d$profile,tab=d$tab,rack="MC-COND",ru=d$ru,
    expected_tabs=vapply(cops_node_tab_specs(node,retired=retired_flag,
      retirement_record=if(retired_flag)retired$record else NULL,actor="root")$tabs,function(t)t$value,""))
})
denied <- cops_svc_agent_user_activity("as-mcp-login01","nobody")
stopifnot(!isTRUE(denied$ok),identical(denied$error$status,"forbidden"))
retired_layout <- cops_build_layout(cops_retired_node(retired$record))
jsonlite::write_json(list(nodes=truth,original_placements_preserved=TRUE,
  original_snapshots_preserved=TRUE,retired=retired$record,
  retired_svg=list(width=retired_layout$W,height=retired_layout$H,
    components=lapply(seq_along(retired_layout$components),function(i){
      c <- retired_layout$components[[i]];list(id=as.character(i),type=c$type,
        index=as.character(cops_or_num(c$idx,0)),label=cops_or_empty(c$label,""))})),
  denied_activity=denied,generation=snapshot$generation_id),file.path(work,"conditional-truth.json"),
  auto_unbox=TRUE,pretty=TRUE,null="null")
cat("Guarded conditional drawer fixture: canonical profiles, original facts, archived SEL and permission denial verified.\n")
