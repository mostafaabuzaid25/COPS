// Example live update bindings for the SVG
function setCpuStatus(id, temp, util) {
  const t = document.getElementById(id + "-temp");
  if (t) t.textContent = `${temp}°C • ${util}%`;
}

function setFanRpm(id, rpm) {
  const t = document.getElementById(id + "-rpm");
  if (t) t.textContent = `${rpm} RPM`;
}

function setNicStatus(id, link, speed) {
  const t = document.getElementById(id + "-status");
  if (t) t.textContent = `${link} • ${speed}`;
}
