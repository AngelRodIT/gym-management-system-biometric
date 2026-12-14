using System;

namespace Gym_System.Core
{
    public class Membresias_agregar
    {
        public long id { get; set; }
        public string Nombre { get; set; }
        public int Duracion { get; set; }
        public decimal Precio { get; set; }
        public string UnidadDuracion { get; set; } // "Días" o "Meses"
        public bool Activa { get; set; } = true;
        public DateTime? FechaRetiro { get; set; }

        public string Estado => Activa ? "Activa" : "Retirada";

        public Membresias_agregar() { }

        public Membresias_agregar(long id, string nombre, int duracion, decimal precio, string unidadDuracion)
            : this(id, nombre, duracion, precio, unidadDuracion, true, null)
        {
        }

        public Membresias_agregar(long id, string nombre, int duracion, decimal precio, string unidadDuracion, bool activa, DateTime? fechaRetiro = null)
        {
            this.id = id;
            Nombre = nombre;
            Duracion = duracion;
            Precio = precio;
            UnidadDuracion = unidadDuracion;
            Activa = activa;
            FechaRetiro = fechaRetiro;
        }
    }
}
