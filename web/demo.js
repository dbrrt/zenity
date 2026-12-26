// Runs the program that the page names, and tells the reader if it cannot.
import { load, run } from "./zenity.js";

const message = document.getElementById("message");
const show = (error) => { message.textContent = error.message; };
try {
  const app = await load(document.getElementById("canvas"), document.body.dataset.program);
  app.onerror = show;
  message.textContent = "";
  run(app);
} catch (error) {
  show(error);
}
