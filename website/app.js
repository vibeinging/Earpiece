(() => {
  "use strict";
  const $ = id => document.getElementById(id);

  const menu = $("menu");
  const nav = $("navigation");
  menu.hidden = false;
  function toggleNav(open) {
    menu.setAttribute("aria-expanded", String(open));
    nav.classList.toggle("is-open", open);
  }
  menu.onclick = event => {
    toggleNav(!nav.classList.contains("is-open"));
    if (!event.detail && nav.classList.contains("is-open")) nav.querySelector("a").focus();
  };
  document.addEventListener("click", event => {
    if (!menu.contains(event.target)) toggleNav(false);
  });
  document.addEventListener("keydown", event => {
    if (event.key === "Escape" && nav.classList.contains("is-open")) {
      toggleNav(false);
      menu.focus();
    }
  });
  document.addEventListener("focusin", event => {
    if (!nav.contains(event.target) && !menu.contains(event.target)) toggleNav(false);
  });

  // Draw the two ribbons once. The native window itself never moves.
  const ribbon = document.querySelector(".ribbon g");
  for (let i = 0; i < 46; i++) {
    const t = i / 45;
    const strand = document.createElementNS("http://www.w3.org/2000/svg", "path");
    strand.setAttribute("d", [
      "M 0 " + (300 + 64 * t),
      "C 182 " + (300 + 76 * t) + " 209 " + (30 + 585 * t) + " 384 278",
      "S 585 " + (205 - 60 * t) + " 776 270",
      "S 981 " + (65 + 516 * t) + " 1200 " + (110 + 145 * t)
    ].join(" "));
    strand.setAttribute("opacity", .19 + .27 * Math.abs(2 * t - 1));
    ribbon.append(strand);
  }

  document.querySelectorAll("[data-switcher]").forEach(group => {
    const controls = group.querySelector('[role="group"]');
    const buttons = controls.querySelectorAll("button");
    controls.hidden = false;
    buttons.forEach(button => {
      button.onclick = () => {
        buttons.forEach(item => {
          item.setAttribute("aria-pressed", String(item === button));
          $(item.getAttribute("aria-controls")).hidden = item !== button;
        });
      };
    });
  });

  function showAnswer() {
    const target = document.querySelector("details:target");
    if (target) target.open = true;
  }
  window.addEventListener("hashchange", showAnswer);
  document.querySelector('a[href="#privacy"]').onclick = () => { $("privacy").open = true; };
  showAnswer();

  function initSimulator() {
    const scenes = {
      idle: { status: "仅通话模式下，等待通话接通。", lines: [] },
      call: {
        status: "飞书会议中，分别记录麦克风和电脑里的声音。",
        lines: [["对方", "周五十家店一起开卖，对吗？"], ["我", "周五先上三家，十家是第二批。"], ["对方", "那今天把这三家的培训安排发我吧。"]]
      },
      summary: {
        status: "会后纪要 · 周五先在三家店开卖，另外十家安排在第二批。",
        lines: [["待办", "对方希望今天收到培训安排。"]]
      },
      bystander: {
        status: "连续录音模式下，已录入声纹。没有识别到你发言的片段可以标为旁听。",
        lines: [["旁听", "下午的培训改到哪个会议室了？"]]
      }
    };
    const meters = document.querySelectorAll(".meters div");
    const buttons = document.querySelectorAll("[data-scene]");
    function change(scene) {
      const sample = scenes[scene];
      buttons.forEach(button => button.setAttribute("aria-pressed", String(button.dataset.scene === scene)));
      meters.forEach((meter, index) => {
        const live = scene === "call" || (scene === "bystander" && index === 0);
        meter.classList.toggle("active", live);
        meter.replaceChildren();
        for (let i = 0; i < 36; i++) {
          const bar = document.createElement("i");
          if (live) {
            bar.style.height = 6 + 18 * Math.sin(i * 4.4 + index) ** 2 + "px";
            bar.style.animationDelay = -(i * .23 + index) + "s";
          }
          meter.append(bar);
        }
      });
      $("sim-status").textContent = sample.status;
      $("sim-lines").replaceChildren(...sample.lines.map(([speaker, text]) => {
        const line = document.createElement("p");
        const who = document.createElement("b");
        who.textContent = speaker;
        if (speaker !== "我") who.className = "other";
        line.append(who, text);
        return line;
      }));
      $("sim-todo").hidden = scene !== "summary";
    }
    buttons.forEach(button => { button.onclick = () => change(button.dataset.scene); });
    change("call");
  }

  // Each link follows its own uploaded asset. Keep the static release when offline.
  document.querySelectorAll("[data-digest]").forEach(button => {
    const label = button.textContent;
    let timer;
    button.hidden = false;
    button.onclick = async () => {
      const hash = button.dataset.digest;
      try {
        await navigator.clipboard.writeText(hash);
        if (hash !== button.dataset.digest) return;
        button.textContent = "校验值已复制";
        clearTimeout(timer);
        timer = setTimeout(() => { button.textContent = label; }, 2200);
      } catch {
        const code = button.closest("article").querySelector("code");
        code.textContent = button.dataset.digest;
        code.hidden = false;
      }
    };
  });

  function updateInstaller(link, asset, version) {
    const card = link.closest("article");
    const button = card.querySelector("[data-digest]");
    const hash = /^sha256:([a-f\d]{64})$/i.exec(asset.digest)?.[1];
    const sameFile = link.href === asset.browser_download_url;
    card.querySelector(".file-info span").textContent = version + " · " + (asset.size / 1048576).toFixed(1) + " MB";
    if (sameFile && (!hash || hash === button.dataset.digest)) return;
    link.href = asset.browser_download_url;
    button.hidden = !hash;
    button.dataset.digest = hash || "";
    card.querySelector("code").hidden = true;
  }

  async function syncLatestRelease() {
    try {
      const res = await fetch("https://api.github.com/repos/vibeinging/Earpiece/releases/latest");
      if (!res.ok) return;
      const {tag_name: version, assets} = await res.json();
      if (!version || !Array.isArray(assets)) return;
      const files = assets.filter(asset => asset.state === "uploaded" && asset.size > 0 &&
        asset.browser_download_url?.startsWith("https://github.com/vibeinging/Earpiece/releases/download/"));
      const mac = files.find(asset => /^Earpiece-[\d.]+\.dmg$/i.test(asset.name));
      if (mac) {
        const intel = files.find(asset => /^Earpiece-.*(?:intel|x86_64|x64).*\.dmg$/i.test(asset.name));
        $("intel").hidden = !intel;
        if (intel) $("intel").href = intel.browser_download_url;
        updateInstaller($("mac"), mac, version);
      }
      const windows = files.filter(asset => /^Earpiece[-_]/i.test(asset.name) && !/arm64|i686|ia32/i.test(asset.name));
      const installer = windows.find(asset => /-setup\.exe$/i.test(asset.name)) ||
                        windows.find(asset => /\.msi$/i.test(asset.name));
      if (installer) updateInstaller($("windows"), installer, version);
    } catch {
      // The page includes verified Mac and Windows links without the API.
    }
  }

  initSimulator();
  syncLatestRelease();
})();
