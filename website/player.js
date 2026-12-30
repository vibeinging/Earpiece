// Both the homepage and the standalone film use the native player and captions.
(() => {
  "use strict";
  const film = document.querySelector(".player video");
  const playButton = document.querySelector(".player button");
  const error = document.querySelector("[data-film-error]");
  const chapters = document.querySelector(".chapters");
  const buttons = Array.from(chapters.querySelectorAll("button"));

  function highlight() {
    const index = buttons.filter(button => film.currentTime >= Number(button.dataset.time)).length - 1;
    buttons.forEach((button, i) => {
      if (i === index) button.setAttribute("aria-current", "time");
      else button.removeAttribute("aria-current");
    });
  }
  function failed() {
    error.hidden = false;
    playButton.hidden = true;
    film.controls = true;
  }
  function play(at) {
    film.controls = true;
    if (at !== undefined) film.currentTime = at;
    film.play().catch(() => { if (film.error) failed(); });
  }
  const watch = document.getElementById("watch");
  if (watch) {
    watch.onclick = event => {
      if (event.metaKey || event.ctrlKey || event.shiftKey || event.altKey) return;
      event.preventDefault();
      play();
      film.focus({preventScroll: true});
      film.scrollIntoView({block: "center"});
    };
  }
  buttons.forEach(button => {
    button.onclick = () => {
      play(Number(button.dataset.time));
      const box = film.getBoundingClientRect();
      const headerBottom = document.querySelector("header").getBoundingClientRect().bottom;
      if (box.top < Math.max(0, headerBottom) || box.bottom > window.innerHeight) {
        film.scrollIntoView({block: "nearest"});
      }
    };
  });
  playButton.onclick = () => {
    play();
    film.focus({preventScroll: true});
  };
  film.onplay = () => { playButton.hidden = true; };
  film.onended = () => { playButton.hidden = false; };
  film.ontimeupdate = highlight;
  film.onerror = failed;
  film.controls = false;
  chapters.hidden = false;
  playButton.hidden = false;
  if (film.error) failed();
  highlight();
})();
