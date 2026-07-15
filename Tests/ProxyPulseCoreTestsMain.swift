import Testing

@main
struct ProxyPulseCoreTestsMain {
    static func main() async {
        await Testing.__swiftPMEntryPoint() as Never
    }
}
