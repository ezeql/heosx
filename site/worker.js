// The app was called Heox: its old address sends everyone to the new one.
export default {
  fetch(request, env) {
    const url = new URL(request.url);
    if (url.hostname === "heox.chech.app") {
      url.hostname = "heosx.chech.app";
      return Response.redirect(url.toString(), 301);
    }
    return env.ASSETS.fetch(request);
  },
};
