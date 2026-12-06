// On a narrow window the bar's links move into a menu that covers the page. Without this script,
// the bar keeps its Download button instead.
const bar = document.querySelector(".bar");
const menuButton = bar.querySelector(".bar-menu");
const setMenu = (open) => {
    bar.classList.toggle("open", open);
    menuButton.setAttribute("aria-expanded", open);
    // While the menu is open, Tab moves only between the bar and the menu.
    for (const region of document.querySelectorAll(".skip, main, footer")) region.inert = open;
};
bar.classList.add("has-menu");
menuButton.onclick = () => setMenu(!bar.classList.contains("open"));
bar.querySelector("nav").onclick = (event) => event.target.closest("a") && setMenu(false);
addEventListener("keydown", (event) => {
    if (event.key !== "Escape" || !bar.classList.contains("open")) return;
    setMenu(false);
    menuButton.focus();
});
matchMedia("(max-width: 46rem)").onchange = () => setMenu(false);
