/* The Copy buttons on the build commands. A refused clipboard (an insecure
   context, or a browser that declines) selects the command instead. */
document.querySelectorAll(".copy").forEach(function (button) {
  var code = button.closest(".cmd").querySelector("code");
  var timer;
  function show(label, state) {
    clearTimeout(timer);
    button.textContent = label;
    if (state) button.dataset.state = state; else delete button.dataset.state;
    timer = setTimeout(function () { button.textContent = "Copy"; delete button.dataset.state; }, 1800);
  }
  function select() {
    var range = document.createRange();
    range.selectNodeContents(code);
    var sel = window.getSelection();
    sel.removeAllRanges();
    sel.addRange(range);
    show("Selected");
  }
  button.addEventListener("click", function () {
    if (navigator.clipboard && window.isSecureContext) {
      navigator.clipboard.writeText(code.textContent.trim()).then(function () { show("Copied", "done"); }, select);
    } else {
      select();
    }
  });
});
