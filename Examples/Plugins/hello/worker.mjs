export default function activate(host) {
  host.panels.handle("hello", async (input) => {
    const greeting = await host.settings.get("greeting")
    const count = (await host.storage.get("count") ?? 0) + 1
    await host.storage.set("count", count)
    return { message: greeting + ", " + (input?.name ?? "Orkyn"), count }
  })
}
