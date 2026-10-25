#!/usr/bin/env Rscript
# Private hardware fixture enrichment for actual Shiny renderer verification.
args <- commandArgs(trailingOnly=TRUE)
stopifnot(length(args)==1L,identical(Sys.getenv("COPS_DEV_INSTANCE"),"1"))
work <- normalizePath(args[[1L]],mustWork=TRUE)
stopifnot(startsWith(work,"/tmp/cops-ui-verify."))
source("R/site.R");source("R/utils.R");source("R/startup_guard.R")
cops_fixture_guard()
for(key in c("COPS_AGENT_REGISTRY","COPS_RACKS","COPS_COLLECTION_DIR","COPS_AUTH_DB","COPS_AUTH_RUNTIME_DB"))
  stopifnot(startsWith(normalizePath(Sys.getenv(key),mustWork=FALSE),paste0(work,"/")))
suppressPackageStartupMessages(library(shiny))
source("R/app_sources.R")
path <- Sys.getenv("COPS_RACKS")
snapshot_path <- file.path(Sys.getenv("COPS_COLLECTION_DIR"),"merged","all.rds")
before <- readRDS(snapshot_path)
con <- cops_registry_db()
# The legacy base seed writes these asset rows directly, without the identity
# aliases normally registered by enrollment. Add the canonical aliases through
# the real registry API so the actual drawer can resolve their full Agent data.
for(name in c("node340","node341"))
  cops_registry_add_alias(paste0("as-",name),name,"fixture","authoritative",con)
placements_before <- DBI::dbGetQuery(con,"SELECT asset_id,rack,ru,height FROM rack_placements ORDER BY asset_id")
cops_registry_close(con)
defs <- list(
  list(name="mcp-gpu01",profile="gpu",ru=38L,height=2L,cpus=2L,gpus=2L,model="PowerEdge R750xa",manufacturer="Dell Inc."),
  list(name="mcp-smp01",profile="smp",ru=33L,height=2L,cpus=4L,gpus=0L,model="R740 synthetic SMP",manufacturer="Dell Inc."),
  list(name="mcp-storage01",profile="storage",ru=27L,height=2L,cpus=2L,gpus=0L,model="SSG-6029P",manufacturer="Supermicro"))
result <- cops_inventory_mutate(path,function(frame) {
  stopifnot(!any(frame$hostname %in% vapply(defs,function(x)x$name,"")))
  for(d in defs) {
    row <- stats::setNames(as.list(rep("",length(COPS_INVENTORY_FILE_COLUMNS))),COPS_INVENTORY_FILE_COLUMNS)
    row$hostname <- d$name;row$rack <- "MC-HW";row$ru <- as.character(d$ru)
    row$height <- as.character(d$height);row$profile <- d$profile
    frame <- rbind(frame,as.data.frame(row,stringsAsFactors=FALSE))
  }
  row <- stats::setNames(as.list(rep("",length(COPS_INVENTORY_FILE_COLUMNS))),COPS_INVENTORY_FILE_COLUMNS)
  row$rack <- "MC-HW";row$ru <- "42";row$height <- "42"
  rbind(frame,as.data.frame(row,stringsAsFactors=FALSE))
},actor="fixture-hardware",op="seed_hardware_fixture",create_infra=TRUE)
stopifnot(isTRUE(result$ok))
now <- format(Sys.time(),"%Y-%m-%dT%H:%M:%SZ",tz="UTC")
metric <- function(value,unit) list(value=value,status="ok",unit=unit,source="agent",collected_at=now)
nodes <- lapply(defs,function(d) {
  processors <- lapply(seq_len(d$cpus),function(i) list(socket=paste0("CPU",i),
    manufacturer="Intel",architecture="x86_64",model="Fixture Xeon 32-core",
    physical_cores=32L,threads=64L,max_mhz=3200,current_mhz=2400,microcode="fixture-0x01",
    cache_l1="1 MiB",cache_l2="32 MiB",cache_l3="64 MiB"))
  memory <- lapply(seq_len(d$cpus*4L),function(i) list(locator=paste0("DIMM_",i),
    bank=paste0("BANK",i),manufacturer="Micron",part_number="FIXTURE-DIMM-32G",
    serial=paste0("FIXTURE-DIMM-",i),size=32768,speed=3200,configured_speed=2933,
    ecc=TRUE,populated=TRUE,type="DDR4",form_factor="DIMM"))
  nics <- list(
    list(name="eno1",state="up",link_type="ether",ipv4=c("192.0.2.150/24"),
      ipv6=c("2001:db8::150/64"),speed=10000,mtu=9000,mac="02:00:00:00:15:00",
      driver="fixture-ethernet",duplex="full",is_uplink=TRUE,gateway="192.0.2.254"),
    list(name="ib0",state="up",link_type="infiniband",ipv4=c("198.51.100.150/24"),
      speed=100000,mtu=4092,mac="02:00:00:00:15:01",driver="fixture-fabric",is_uplink=FALSE))
  drives <- lapply(1:4,function(i)list(name=paste0("nvme",i-1L,"n1"),size="1.92 TB",
    size_gb=1920,model="Fixture NVMe",type="NVMe",state="online",
    serial=paste0("FIXTURE-NVME-",i),transport="pcie"))
  gpu_devices <- lapply(seq_len(d$gpus),function(i)list(index=i-1L,
    name="NVIDIA A100-SXM4-40GB",brand="NVIDIA",pci=sprintf("0000:%02d:00.0",i*16),
    uuid=paste0("GPU-FIXTURE-",i),temperature_c=if(i==1L)35 else 62,
    utilization_pct=if(i==1L)0 else 67.25,power_w=if(i==1L)0 else 212.5,
    power_limit_w=400,memory_total_mb=40960,memory_used_mb=if(i==1L)0 else 10240,
    driver_version="fixture-driver"))
  sdr <- paste("TEMP_PSU0 | 29 degrees C | ok","TEMP_PSU1 | 31 degrees C | ok",
    "PWR_PSU0 | 390 Watts | ok","PWR_PSU1 | 0 Watts | ok",
    "STATUS_PSU0 | 0x00 | ok","STATUS_PSU1 | 0x00 | ok",
    "FAN1 | 4200 RPM | ok","FAN2 | 0 RPM | ok",sep="\n")
  list(node=d$name,hostname=d$name,profile=d$profile,cluster="ui-test",
    location=list(rack="MC-HW",rack_unit=d$ru),has_gpu=d$gpus>0,power="on",
    health=list(state="HEALTHY",reasons=list()),collected_at=now,
    hardware=list(manufacturer=d$manufacturer,model=d$model,serial=paste0("FIXTURE-",d$name),
      bios_version="fixture-1.0",kernel="fixture-kernel",cpu_model="Fixture Xeon 32-core"),
    inventory=list(source="agent",system=list(manufacturer=d$manufacturer,product_name=d$model,
      chassis="Rack mount",serial=paste0("FIXTURE-",d$name)),processors=processors,memory=memory,
      nics=nics,drives=drives),
    os=list(cpu_pct=metric(0,"%"),memory_pct=metric(37.5,"%"),
      memory_total_mb=metric(length(memory)*32768,"MiB"),
      memory_available_mb=metric(length(memory)*32768*.625,"MiB"),
      ncpu=metric(d$cpus*64L,"logical CPUs"),load_1=metric(0,""),
      load_5=metric(.5,""),load_15=metric(0,""),uptime_s=metric(86400,"s")),
    bmc=list(status="ok",power_state="on",power_w=metric(390,"W"),
      inlet_temp_c=metric(22.25,"C"),cpu_temp_max_c=metric(54.5,"C"),
      sdr=list(raw=sdr),collected_at=now),
    ssh=list(status="reachable",collected_at=now),
    gpu=if(d$gpus>0)list(status="ok",devices=gpu_devices,count=d$gpus,
      model="NVIDIA A100-SXM4-40GB",driver_version="fixture-driver",
      cuda_version="fixture-CUDA",utilization_pct=metric(33.625,"%"),
      utilization_max_pct=67.25,temperature_max_c=62,
      power_total_w=metric(212.5,"W"))else
      list(status="not_applicable",devices=list()),
    slurm=list(status="collected",state="IDLE",state_base="IDLE",state_flags=list(),
      partitions="ui-test",active_jobs=0L,users=list(),collected_at=now),
    services=list(status="COLLECTED",services=list()),
    sources=list(ssh=list(state="collected",collected_at=now),
      ipmi=list(state="collected",collected_at=now),slurm=list(state="collected",collected_at=now)),
    modes=list(cpu=metric(0,"%"),power=metric(390,"W"),
      temperature=metric(22.25,"C"),slurm=list(status="ok",label="IDLE",source="slurm",collected_at=now)))
})
names(nodes) <- vapply(defs,function(x)x$name,"")
snapshot <- before
for(name in names(nodes))snapshot$nodes[[name]] <- nodes[[name]]
snapshot$generation_id <- "gen-mcp-rich-hardware-0001"
snapshot$generated_at <- now
snapshot$meta$generation_id <- snapshot$generation_id
snapshot$meta$generated_at <- now
snapshot$meta$node_count <- length(snapshot$nodes)
merged <- dirname(snapshot_path)
j <- tempfile(tmpdir=merged);r <- tempfile(tmpdir=merged);g <- tempfile(tmpdir=merged)
jsonlite::write_json(snapshot,j,auto_unbox=TRUE,digits=NA,null="null")
saveRDS(snapshot,r)
jsonlite::write_json(snapshot[c("generation_id","generated_at","meta")],g,auto_unbox=TRUE)
stopifnot(file.rename(j,file.path(merged,"all.json")),file.rename(r,snapshot_path),
          file.rename(g,file.path(merged,"generation.json")))
con <- cops_registry_db()
placements_after <- DBI::dbGetQuery(con,"SELECT asset_id,rack,ru,height FROM rack_placements ORDER BY asset_id")
canonical <- DBI::dbGetQuery(con,
 "SELECT a.canonical_hostname,a.profile,p.rack,p.ru,p.height FROM assets a JOIN rack_placements p ON p.asset_id=a.asset_id WHERE p.rack='MC-HW' ORDER BY a.canonical_hostname")
cops_registry_close(con)
old_after <- placements_after[match(placements_before$asset_id,placements_after$asset_id),,drop=FALSE]
rownames(old_after) <- NULL
rownames(placements_before) <- NULL
jsonlite::write_json(list(before=placements_before,after=placements_after,
  comparison=all.equal(placements_before,old_after)),
  file.path(work,"hardware-placement-audit.json"),auto_unbox=TRUE,pretty=TRUE,null="null")
if(!identical(placements_before,old_after))
  cat("Original placement audit: ",paste(capture.output(all.equal(placements_before,old_after)),collapse="; "),"\n",sep="")
stopifnot(identical(placements_before,old_after),nrow(canonical)==3L)
again <- readRDS(snapshot_path)
stopifnot(all(vapply(names(before$nodes),function(n)identical(before$nodes[[n]],again$nodes[[n]]),logical(1))))
truth <- lapply(names(nodes),function(name) {
  d <- defs[[match(name,vapply(defs,function(x)x$name,""))]]
  inv <- cops_normalize_inventory(nodes[[name]])
  layout <- cops_build_layout(nodes[[name]])
  stopifnot(length(inv$processors)==d$cpus,length(inv$gpus)==d$gpus,
    length(inv$memory)==d$cpus*4L,length(inv$drives)==4L,length(inv$nics)==2L)
  list(name=name,profile=d$profile,rack="MC-HW",ru=d$ru,height=d$height,
    expected_tabs=vapply(cops_node_tab_specs(nodes[[name]],actor="root")$tabs,function(x)x$value,""),
    normalized_counts=list(cpu=length(inv$processors),dimm=length(inv$memory),
      gpu=length(inv$gpus),drive=length(inv$drives),nic=length(inv$nics)),
    detail_html=stats::setNames(lapply(seq_along(layout$components),function(i)
      as.character(cops_component_detail(layout$components[[i]],nodes[[name]],list(),list()))),
      as.character(seq_along(layout$components))),
    svg=list(width=layout$W,height=layout$H,components=lapply(seq_along(layout$components),function(i) {
      c <- layout$components[[i]]
      list(id=as.character(i),type=c$type,index=as.character(cops_or_num(c$idx,0)),
           label=cops_or_empty(c$label,""),tooltip=if(identical(c$type,"title"))NULL else as.character(c$tooltip))
    })))
})
agent <- cops_agent_for_node("node340")
stopifnot(!is.null(agent),!is.null(agent$asset),
  identical(before$nodes$node341$bmc$power_w$status,"not_collected"),
  is.null(before$nodes$node341$bmc$power_w$value))
jsonlite::write_json(list(nodes=truth,canonical=canonical,
  full_agent=list(node="node340",asset_id=agent$asset$asset_id,
    agent_id=agent$asset$agent_id,agent_version=agent$asset$agent_version),
  unavailable=list(node="node341",power_state=before$nodes$node341$bmc$power_state,
    power_status=before$nodes$node341$bmc$power_w$status,power_value=NULL),
  original_placements_preserved=TRUE,original_snapshots_preserved=TRUE,
  source="Private synthetic fixtures through canonical inventory mutation and Agent-shaped snapshot; no live request.",
  generation=snapshot$generation_id),file.path(work,"hardware-truth.json"),
  auto_unbox=TRUE,pretty=TRUE,null="null")
cat("Guarded rich hardware fixture: canonical GPU/SMP/storage placements and original facts preserved.\n")
